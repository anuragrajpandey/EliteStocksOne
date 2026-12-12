import 'dart:async';

import 'package:flutter/foundation.dart' show ValueNotifier;
import 'package:shared_preferences/shared_preferences.dart';

import 'catalog_store.dart';
import 'diagnostics.dart';
import 'models.dart';
import 'xtream.dart';

/// Shared catalog cache used by Home, Search, browse pages and details.
///
/// Two details matter here:
///  * futures are cached immediately, so screens asking for the same content
///    while it is still loading share one request;
///  * provider work is gently scheduled, preventing a newly-built page from
///    opening a large burst of simultaneous connections.
class CatalogPreloadProgress {
  const CatalogPreloadProgress({
    required this.stage,
    required this.percent,
    required this.movies,
    required this.series,
    required this.live,
  });

  final String stage;
  final double percent;
  final int movies;
  final int series;
  final int live;
}

class CatalogCache {
  CatalogCache._();
  static final CatalogCache instance = CatalogCache._();

  _RequestScheduler _requests = _RequestScheduler(maxConcurrent: 3);
  XtreamClient? _owner;
  int _epoch = 0;

  /// Screens listen to this for a quiet cached-first upgrade. The first read
  /// can paint SQLite data immediately; once the provider returns newer data,
  /// the relevant screen refreshes without showing a full-page loader.
  final ValueNotifier<int> revision = ValueNotifier<int>(0);

  Future<List<Category>>? _vodCategories;
  Future<List<Category>>? _seriesCategories;
  Future<List<Category>>? _liveCategories;

  final Map<String, Future<List<VodStream>>> _vodStreams = {};
  final Map<String, Future<List<Series>>> _series = {};
  final Map<String, Future<List<LiveStream>>> _liveStreams = {};
  final Map<int, Future<VodInfo>> _vodInfo = {};
  final Map<int, Future<SeriesInfo>> _seriesInfo = {};
  final Map<String, Future<void>> _allImports = {};
  final Set<String> _logoEnrichments = {};

  Future<List<Category>> vod(XtreamClient client, {bool priority = false}) {
    _ensureOwner(client);
    if (client.creds.isDemo) {
      return _vodCategories ??= client.vodCategories();
    }
    return _vodCategories ??= _loadCategoriesCachedFirst(
      client,
      'movie',
      client.vodCategories,
      setMemory: (value) => _vodCategories = Future.value(value),
      priority: priority,
    );
  }

  Future<List<Category>> series(XtreamClient client, {bool priority = false}) {
    _ensureOwner(client);
    if (client.creds.isDemo) {
      return _seriesCategories ??= client.seriesCategories();
    }
    return _seriesCategories ??= _loadCategoriesCachedFirst(
      client,
      'series',
      client.seriesCategories,
      setMemory: (value) => _seriesCategories = Future.value(value),
      priority: priority,
    );
  }

  Future<List<Category>> live(XtreamClient client, {bool priority = false}) {
    _ensureOwner(client);
    if (client.creds.isDemo) {
      return _liveCategories ??= client.liveCategories();
    }
    return _liveCategories ??= _loadCategoriesCachedFirst(
      client,
      'live',
      client.liveCategories,
      setMemory: (value) => _liveCategories = Future.value(value),
      priority: priority,
    );
  }

  Future<List<VodStream>> vodStreams(
    XtreamClient client,
    String? categoryId, {
    bool priority = false,
  }) {
    _ensureOwner(client);
    final bucket = categoryId ?? '*';
    if (client.creds.isDemo) {
      return _memoized(
        _vodStreams,
        bucket,
        () => client.vodStreams(categoryId),
      );
    }
    return _memoized(
      _vodStreams,
      bucket,
      () => _loadItemsCachedFirst<VodStream>(
        client,
        () => client.vodStreams(categoryId),
        read: (scope) => CatalogStore.instance
            .vodPage(scope, bucket: bucket, limit: 100000)
            .then((page) => page.items),
        write: (scope, value, generation) => CatalogStore.instance.replaceVod(
          scope,
          bucket,
          value,
          generation: generation,
        ),
        setMemory: (value) => _vodStreams[bucket] = Future.value(value),
        priority: priority,
      ),
    );
  }

  Future<List<Series>> seriesItems(
    XtreamClient client,
    String? categoryId, {
    bool priority = false,
  }) {
    _ensureOwner(client);
    final bucket = categoryId ?? '*';
    if (client.creds.isDemo) {
      return _memoized(_series, bucket, () => client.series(categoryId));
    }
    return _memoized(
      _series,
      bucket,
      () => _loadItemsCachedFirst<Series>(
        client,
        () => client.series(categoryId),
        read: (scope) => CatalogStore.instance
            .seriesPage(scope, bucket: bucket, limit: 100000)
            .then((page) => page.items),
        write: (scope, value, generation) => CatalogStore.instance
            .replaceSeries(scope, bucket, value, generation: generation),
        setMemory: (value) => _series[bucket] = Future.value(value),
        priority: priority,
      ),
    );
  }

  Future<List<LiveStream>> liveStreams(
    XtreamClient client,
    String? categoryId, {
    bool priority = false,
  }) {
    _ensureOwner(client);
    final bucket = categoryId ?? '*';
    if (client.creds.isDemo) {
      return _memoized(
        _liveStreams,
        bucket,
        () => client.liveStreams(categoryId),
      );
    }
    return _memoized(
      _liveStreams,
      bucket,
      () => _loadItemsCachedFirst<LiveStream>(
        client,
        () => client.liveStreams(categoryId),
        read: (scope) => CatalogStore.instance
            .livePage(scope, bucket: bucket, limit: 100000)
            .then((page) => page.items),
        write: (scope, value, generation) => CatalogStore.instance.replaceLive(
          scope,
          bucket,
          value,
          generation: generation,
        ),
        setMemory: (value) {
          _liveStreams[bucket] = Future.value(value);
          _scheduleLogoEnrichment(client, bucket, value);
        },
        priority: priority,
      ),
    );
  }

  Future<VodInfo> vodInfo(XtreamClient client, int id) {
    _ensureOwner(client);
    return _memoized(
      _vodInfo,
      id,
      () => _requests.run(() => client.vodInfo(id), priority: true),
    );
  }

  Future<SeriesInfo> seriesInfo(XtreamClient client, int id) {
    _ensureOwner(client);
    return _memoized(
      _seriesInfo,
      id,
      () => _requests.run(() => client.seriesInfo(id), priority: true),
    );
  }

  void clear() {
    _owner = null;
    _reset();
  }

  void _ensureOwner(XtreamClient client) {
    if (_owner == null) {
      _owner = client;
      return;
    }
    if (identical(_owner, client)) return;
    _reset();
    _owner = client;
  }

  void _reset() {
    // Give the new account a fresh queue as well as fresh maps. Requests that
    // are already running may finish for their disposed screen, but cannot
    // delay or populate the new profile's cache.
    _requests = _RequestScheduler(maxConcurrent: 3);
    _epoch++;
    _vodCategories = null;
    _seriesCategories = null;
    _liveCategories = null;
    _vodStreams.clear();
    _series.clear();
    _liveStreams.clear();
    _vodInfo.clear();
    _seriesInfo.clear();
    _allImports.clear();
    _logoEnrichments.clear();
  }

  void _scheduleLogoEnrichment(
    XtreamClient client,
    String bucket,
    List<LiveStream> channels,
  ) {
    if (client.creds.isDemo || channels.isEmpty) return;
    final signature = Object.hashAll([
      bucket,
      for (final channel in channels)
        '${channel.streamId}|${channel.icon}|${channel.fallbackIcon}|'
            '${channel.epgId}|${channel.epgName}',
    ]).toString();
    if (!_logoEnrichments.add(signature)) return;
    final epoch = _epoch;
    final scope = client.catalogScope;
    unawaited(() async {
      try {
        final enriched = await client.enrichLiveLogos(channels);
        if (_sameItems(channels, enriched)) return;
        await CatalogStore.instance.replaceLive(
          scope,
          bucket,
          enriched,
          generation: _generation(),
        );
        if (epoch != _epoch || !identical(_owner, client)) return;
        _liveStreams[bucket] = Future.value(enriched);
        revision.value++;
      } catch (_) {
        // Artwork enrichment is optional and never affects channel playback.
      }
    }());
  }

  Future<List<Category>> _loadCategoriesCachedFirst(
    XtreamClient client,
    String kind,
    Future<List<Category>> Function() fetch, {
    required void Function(List<Category>) setMemory,
    bool priority = false,
  }) async {
    final scope = client.catalogScope;
    final epoch = _epoch;
    final cached = await CatalogStore.instance.categories(scope, kind);
    if (cached.isNotEmpty) {
      unawaited(
        _refreshCategories(
          client,
          scope,
          kind,
          fetch,
          cached,
          epoch: epoch,
          priority: priority,
          setMemory: setMemory,
        ),
      );
      return cached;
    }
    return _refreshCategories(
      client,
      scope,
      kind,
      fetch,
      cached,
      epoch: epoch,
      priority: priority,
      setMemory: setMemory,
      notify: false,
    );
  }

  Future<List<Category>> _refreshCategories(
    XtreamClient client,
    String scope,
    String kind,
    Future<List<Category>> Function() fetch,
    List<Category> previous, {
    required int epoch,
    required bool priority,
    required void Function(List<Category>) setMemory,
    bool notify = true,
  }) async {
    // Capture the generation before network work begins. If this account is
    // cleared while the request is in flight, CatalogStore's profile floor
    // rejects the late response.
    final generation = _generation();
    final fresh =
        (await _retry(() => _requests.run(fetch, priority: priority))) ??
        const <Category>[];
    if (fresh.isEmpty && previous.isEmpty && !client.creds.isM3u) {
      AppDiagnostics.instance.record('Catalog', '$kind categories returned no data after three attempts.');
    }
    final reliable = fresh.isNotEmpty || previous.isEmpty ? fresh : previous;
    if (fresh.isNotEmpty || client.creds.isM3u) {
      await CatalogStore.instance.replaceCategories(
        scope,
        kind,
        fresh,
        generation: generation,
      );
    }
    if (epoch == _epoch && identical(_owner, client)) {
      setMemory(reliable);
      if (notify && !_sameCategories(previous, reliable)) revision.value++;
    }
    return reliable;
  }

  Future<List<T>> _loadItemsCachedFirst<T>(
    XtreamClient client,
    Future<List<T>> Function() fetch, {
    required Future<List<T>> Function(String scope) read,
    required Future<bool> Function(String scope, List<T> value, int generation)
    write,
    required void Function(List<T>) setMemory,
    required bool priority,
  }) async {
    final scope = client.catalogScope;
    final epoch = _epoch;
    final cached = await read(scope);
    Future<List<T>> refresh({bool notify = true}) async {
      // See _refreshCategories: request-start ordering prevents an obsolete
      // response from repopulating a profile after logout or account switch.
      final generation = _generation();
      List<T> fresh;
      try {
        fresh = await _requests.run(fetch, priority: priority);
      } catch (error) {
        AppDiagnostics.instance.record('Catalog', 'Content request failed (${error.runtimeType}); ${cached.isEmpty ? 'no cached items available' : 'showing cached content'}.');
        if (epoch == _epoch && identical(_owner, client)) setMemory(cached);
        return cached;
      }
      final reliable = fresh.isNotEmpty || cached.isEmpty ? fresh : cached;
      if (fresh.isNotEmpty || client.creds.isM3u) {
        await write(scope, fresh, generation);
      }
      if (epoch == _epoch && identical(_owner, client)) {
        setMemory(reliable);
        if (notify && !_sameItems(cached, reliable)) revision.value++;
      }
      return reliable;
    }

    if (cached.isNotEmpty) {
      unawaited(refresh());
      return cached;
    }
    return refresh(notify: false);
  }

  /// Page APIs used by catalog/search surfaces that do not need an entire
  /// provider response in memory. Network refresh still flows through the
  /// ordinary methods above and atomically replaces the indexed bucket.
  Future<CatalogPage<VodStream>> vodPage(
    XtreamClient client, {
    String? categoryId,
    int offset = 0,
    int limit = CatalogStore.defaultPageSize,
    String query = '',
    String sort = 'default',
  }) async {
    _ensureOwner(client);
    if (client.creds.isDemo) {
      return _memoryPage(
        await vodStreams(client, categoryId),
        offset: offset,
        limit: limit,
        query: query,
        sort: sort,
        name: (item) => item.name,
        rating: (item) => item.rating,
        recent: (item) => mediaAddedValue(item.added),
        year: (item) => _yearValue(item.name),
      );
    }
    final bucket = categoryId ?? '*';
    final scope = client.catalogScope;
    final cached = await CatalogStore.instance.vodPage(
      scope,
      bucket: bucket,
      offset: offset,
      limit: limit,
      query: query,
      sort: sort,
    );
    final exactLocal = await CatalogStore.instance.hasItems(
      scope,
      'movie',
      bucket: bucket,
    );
    final anyLocal =
        exactLocal ||
        (categoryId == null &&
            await CatalogStore.instance.hasItems(scope, 'movie'));
    // Some Xtream panels time out or reject get_vod_streams without a
    // category even though their category endpoints are fast. Search those
    // buckets in provider order and stop at the first matching batch. This
    // makes a cold title search useful in seconds instead of waiting for the
    // unreliable whole-provider response and then importing every category.
    if (categoryId == null &&
        query.trim().isNotEmpty &&
        !exactLocal &&
        cached.items.isEmpty) {
      return _searchVodCategories(
        client,
        query: query,
        offset: offset,
        limit: limit,
        sort: sort,
      );
    }
    if (cached.items.isNotEmpty || anyLocal) {
      // Never import the entire provider while the user is actively searching.
      // A large IPTV catalog can contain hundreds of thousands of entries and
      // that background import can spike memory/CPU and terminate the app.
      if (categoryId == null && !exactLocal && query.trim().isEmpty) {
        unawaited(_importAllVod(client, scope));
      } else {
        unawaited(vodStreams(client, categoryId, priority: true));
      }
      return cached;
    }
    var direct = await vodStreams(client, categoryId, priority: true);
    if (categoryId == null && direct.isEmpty) {
      await _importAllVod(client, scope);
      direct = await vodStreams(client, categoryId, priority: true);
    }
    final stored = await CatalogStore.instance.vodPage(
      scope,
      bucket: bucket,
      offset: offset,
      limit: limit,
      query: query,
      sort: sort,
    );
    return stored.items.isNotEmpty || direct.isEmpty
        ? stored
        : _memoryPage(
            direct,
            offset: offset,
            limit: limit,
            query: query,
            sort: sort,
            name: (item) => item.name,
            rating: (item) => item.rating,
            recent: (item) => mediaAddedValue(item.added),
            year: (item) => _yearValue(item.name),
          );
  }

  Future<CatalogPage<VodStream>> _searchVodCategories(
    XtreamClient client, {
    required String query,
    required int offset,
    required int limit,
    required String sort,
  }) async {
    final categories = await vod(client, priority: true)
        .timeout(
          const Duration(seconds: 2),
          onTimeout: () => <Category>[],
        )
        .catchError((_) => <Category>[]);
    final normalized = query.trim().toLowerCase();
    final matches = <int, VodStream>{};
    const candidateLimit = 6;
    const batchSize = 3;
    for (var start = 0;
        start < categories.length && start < candidateLimit;
        start += batchSize) {
      final batch = categories.skip(start).take(batchSize);
      final results = await Future.wait(
        batch.map(
          (category) => vodStreams(
            client,
            category.id,
            priority: true,
          ).timeout(
            const Duration(milliseconds: 900),
            onTimeout: () => <VodStream>[],
          ).catchError((_) => <VodStream>[]),
        ),
      );
      for (final items in results) {
        for (final item in items) {
          if (item.name.toLowerCase().contains(normalized)) {
            matches[item.streamId] = item;
          }
        }
      }
      if (matches.isNotEmpty) break;
    }
    return _memoryPage(
      matches.values.toList(growable: false),
      offset: offset,
      limit: limit,
      query: query,
      sort: sort,
      name: (item) => item.name,
      rating: (item) => item.rating,
      recent: (item) => mediaAddedValue(item.added),
      year: (item) => _yearValue(item.name),
    );
  }

  Future<CatalogPage<Series>> _searchSeriesCategories(
    XtreamClient client, {
    required String query,
    required int offset,
    required int limit,
    required String sort,
  }) async {
    final categories = await series(client, priority: true)
        .timeout(
          const Duration(seconds: 2),
          onTimeout: () => <Category>[],
        )
        .catchError((_) => <Category>[]);
    final normalized = query.trim().toLowerCase();
    final candidates = categories.take(6).toList(growable: false);
    final matches = <int, Series>{};
    const batchSize = 3;
    for (var start = 0; start < candidates.length; start += batchSize) {
      final batch = candidates.skip(start).take(batchSize);
      final results = await Future.wait(
        batch.map(
          (category) => seriesItems(client, category.id, priority: true)
              .timeout(
                const Duration(milliseconds: 900),
                onTimeout: () => <Series>[],
              )
              .catchError((_) => <Series>[]),
        ),
      );
      for (final items in results) {
        for (final item in items) {
          if (item.name.toLowerCase().contains(normalized)) {
            matches[item.seriesId] = item;
          }
        }
      }
      if (matches.isNotEmpty) break;
    }
    return _memoryPage(
      matches.values.toList(growable: false),
      offset: offset,
      limit: limit,
      query: query,
      sort: sort,
      name: (item) => item.name,
      rating: (item) => item.rating,
      recent: (item) => _yearValue(
        item.releaseDate.isEmpty ? item.name : item.releaseDate,
      ),
      year: (item) => _yearValue(
        item.releaseDate.isEmpty ? item.name : item.releaseDate,
      ),
    );
  }

  Future<CatalogPage<LiveStream>> _searchLiveCategories(
    XtreamClient client, {
    required String query,
    required int offset,
    required int limit,
    required String sort,
  }) async {
    final categories = await live(client, priority: true)
        .timeout(
          const Duration(seconds: 2),
          onTimeout: () => <Category>[],
        )
        .catchError((_) => <Category>[]);
    final normalized = query.trim().toLowerCase();
    final candidates = categories.take(6).toList(growable: false);
    final matches = <int, LiveStream>{};
    const batchSize = 3;
    for (var start = 0; start < candidates.length; start += batchSize) {
      final batch = candidates.skip(start).take(batchSize);
      final results = await Future.wait(
        batch.map(
          (category) => liveStreams(client, category.id, priority: true)
              .timeout(
                const Duration(milliseconds: 900),
                onTimeout: () => <LiveStream>[],
              )
              .catchError((_) => <LiveStream>[]),
        ),
      );
      for (final items in results) {
        for (final item in items) {
          if (item.name.toLowerCase().contains(normalized)) {
            matches[item.streamId] = item;
          }
        }
      }
      if (matches.isNotEmpty) break;
    }
    return _memoryPage(
      matches.values.toList(growable: false),
      offset: offset,
      limit: limit,
      query: query,
      sort: sort,
      name: (item) => item.name,
      rating: (_) => 0,
      recent: (_) => 0,
      year: (_) => 0,
    );
  }

  Future<CatalogPage<Series>> seriesPage(
    XtreamClient client, {
    String? categoryId,
    int offset = 0,
    int limit = CatalogStore.defaultPageSize,
    String query = '',
    String sort = 'default',
  }) async {
    _ensureOwner(client);
    if (client.creds.isDemo) {
      return _memoryPage(
        await seriesItems(client, categoryId),
        offset: offset,
        limit: limit,
        query: query,
        sort: sort,
        name: (item) => item.name,
        rating: (item) => item.rating,
        recent: (item) =>
            _yearValue(item.releaseDate.isEmpty ? item.name : item.releaseDate),
        year: (item) =>
            _yearValue(item.releaseDate.isEmpty ? item.name : item.releaseDate),
      );
    }
    final bucket = categoryId ?? '*';
    final scope = client.catalogScope;
    final cached = await CatalogStore.instance.seriesPage(
      scope,
      bucket: bucket,
      offset: offset,
      limit: limit,
      query: query,
      sort: sort,
    );
    final exactLocal = await CatalogStore.instance.hasItems(
      scope,
      'series',
      bucket: bucket,
    );
    final anyLocal =
        exactLocal ||
        (categoryId == null &&
            await CatalogStore.instance.hasItems(scope, 'series'));
    if (categoryId == null &&
        query.trim().isNotEmpty &&
        !exactLocal &&
        cached.items.isEmpty) {
      return _searchSeriesCategories(
        client,
        query: query,
        offset: offset,
        limit: limit,
        sort: sort,
      );
    }
    if (cached.items.isNotEmpty || anyLocal) {
      // Searching must stay lightweight. Do not kick off the full-series
      // catalog import behind the search UI.
      if (categoryId == null && !exactLocal && query.trim().isEmpty) {
        unawaited(_importAllSeries(client, scope));
      } else {
        unawaited(seriesItems(client, categoryId, priority: true));
      }
      return cached;
    }
    var direct = await seriesItems(client, categoryId, priority: true);
    if (categoryId == null && direct.isEmpty) {
      await _importAllSeries(client, scope);
      direct = await seriesItems(client, categoryId, priority: true);
    }
    final stored = await CatalogStore.instance.seriesPage(
      scope,
      bucket: bucket,
      offset: offset,
      limit: limit,
      query: query,
      sort: sort,
    );
    return stored.items.isNotEmpty || direct.isEmpty
        ? stored
        : _memoryPage(
            direct,
            offset: offset,
            limit: limit,
            query: query,
            sort: sort,
            name: (item) => item.name,
            rating: (item) => item.rating,
            recent: (item) => _yearValue(
              item.releaseDate.isEmpty ? item.name : item.releaseDate,
            ),
            year: (item) => _yearValue(
              item.releaseDate.isEmpty ? item.name : item.releaseDate,
            ),
          );
  }

  Future<CatalogPage<LiveStream>> livePage(
    XtreamClient client, {
    String? categoryId,
    int offset = 0,
    int limit = CatalogStore.defaultPageSize,
    String query = '',
    String sort = 'default',
  }) async {
    _ensureOwner(client);
    if (client.creds.isDemo) {
      return _memoryPage(
        await liveStreams(client, categoryId),
        offset: offset,
        limit: limit,
        query: query,
        sort: sort,
        name: (item) => item.name,
        rating: (_) => 0,
        recent: (_) => 0,
        year: (_) => 0,
      );
    }
    final bucket = categoryId ?? '*';
    final scope = client.catalogScope;
    final cached = await CatalogStore.instance.livePage(
      scope,
      bucket: bucket,
      offset: offset,
      limit: limit,
      query: query,
      sort: sort,
    );
    final exactLocal = await CatalogStore.instance.hasItems(
      scope,
      'live',
      bucket: bucket,
    );
    final anyLocal =
        exactLocal ||
        (categoryId == null &&
            await CatalogStore.instance.hasItems(scope, 'live'));
    if (categoryId == null &&
        query.trim().isNotEmpty &&
        !exactLocal &&
        cached.items.isEmpty) {
      return _searchLiveCategories(
        client,
        query: query,
        offset: offset,
        limit: limit,
        sort: sort,
      );
    }
    if (cached.items.isNotEmpty || anyLocal) {
      // Keep live search isolated from the full-provider import path.
      if (categoryId == null && !exactLocal && query.trim().isEmpty) {
        unawaited(_importAllLive(client, scope));
      } else {
        unawaited(liveStreams(client, categoryId, priority: true));
      }
      return cached;
    }
    var direct = await liveStreams(client, categoryId, priority: true);
    if (categoryId == null && direct.isEmpty) {
      await _importAllLive(client, scope);
      direct = await liveStreams(client, categoryId, priority: true);
    }
    final stored = await CatalogStore.instance.livePage(
      scope,
      bucket: bucket,
      offset: offset,
      limit: limit,
      query: query,
      sort: sort,
    );
    return stored.items.isNotEmpty || direct.isEmpty
        ? stored
        : _memoryPage(
            direct,
            offset: offset,
            limit: limit,
            query: query,
            sort: sort,
            name: (item) => item.name,
            rating: (_) => 0,
            recent: (_) => 0,
            year: (_) => 0,
          );
  }


  /// Progress reported while a complete provider catalog is being staged.
  ///
  /// Counts are the number of records fetched into the local catalog index.
  /// The index is written per category, so a large provider never needs to
  /// keep the complete library in Dart memory at once.
  static const Duration defaultRefreshInterval = Duration(hours: 12);

  String _preloadKey(XtreamClient client) =>
      'catalog_preload_complete_' + client.catalogScope;

  Future<bool> hasCompletedInitialLoad(XtreamClient client) async {
    final prefs = await SharedPreferences.getInstance();
    return prefs.getInt(_preloadKey(client)) != null;
  }

  Future<DateTime?> lastCompletedLoad(XtreamClient client) async {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getInt(_preloadKey(client));
    return raw == null ? null : DateTime.fromMillisecondsSinceEpoch(raw);
  }

  Future<void> clearPreloadMarker(XtreamClient client) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove(_preloadKey(client));
  }


  Future<void> preloadAll(
    XtreamClient client, {
    required void Function(CatalogPreloadProgress progress) onProgress,
  }) async {
    if (CatalogStore.instance.isDisabledForWidgetTests) {
      onProgress(
        const CatalogPreloadProgress(
          stage: 'Library ready',
          percent: 1,
          movies: 0,
          series: 0,
          live: 0,
        ),
      );
      return;
    }
    _ensureOwner(client);
    final scope = client.catalogScope;
    var movieCount = 0;
    var seriesCount = 0;
    var liveCount = 0;

    onProgress(
      CatalogPreloadProgress(
        stage: 'Preparing your library',
        percent: 0,
        movies: 0,
        series: 0,
        live: 0,
      ),
    );

    final movieCategories = await _refreshPreloadCategories(
      client,
      'movie',
      client.vodCategories,
    );
    await _preloadVod(
      client,
      scope,
      movieCategories,
      onProgress: (done, total, count) {
        movieCount = count;
        onProgress(
          CatalogPreloadProgress(
            stage: 'Loading movies',
            percent: 0.05 + (done / total.clamp(1, 1 << 30)) * 0.28,
            movies: movieCount,
            series: seriesCount,
            live: liveCount,
          ),
        );
      },
    );

    final seriesCategories = await _refreshPreloadCategories(
      client,
      'series',
      client.seriesCategories,
    );
    await _preloadSeries(
      client,
      scope,
      seriesCategories,
      onProgress: (done, total, count) {
        seriesCount = count;
        onProgress(
          CatalogPreloadProgress(
            stage: 'Loading shows',
            percent: 0.35 + (done / total.clamp(1, 1 << 30)) * 0.30,
            movies: movieCount,
            series: seriesCount,
            live: liveCount,
          ),
        );
      },
    );

    final liveCategories = await _refreshPreloadCategories(
      client,
      'live',
      client.liveCategories,
    );
    await _preloadLive(
      client,
      scope,
      liveCategories,
      onProgress: (done, total, count) {
        liveCount = count;
        onProgress(
          CatalogPreloadProgress(
            stage: 'Loading TV channels',
            percent: 0.65 + (done / total.clamp(1, 1 << 30)) * 0.33,
            movies: movieCount,
            series: seriesCount,
            live: liveCount,
          ),
        );
      },
    );

    revision.value++;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setInt(
      _preloadKey(client),
      DateTime.now().millisecondsSinceEpoch,
    );
    onProgress(
      CatalogPreloadProgress(
        stage: 'Library ready',
        percent: 1,
        movies: movieCount,
        series: seriesCount,
        live: liveCount,
      ),
    );
  }

  Future<List<Category>> _refreshPreloadCategories(
    XtreamClient client,
    String kind,
    Future<List<Category>> Function() fetch,
  ) async {
    try {
      final categories = await _retryRequest(fetch);
      await CatalogStore.instance.replaceCategories(
        client.catalogScope,
        kind,
        categories,
        generation: _generation(),
      );
      return categories;
    } catch (error) {
      AppDiagnostics.instance.record(
        'Catalog',
        'Initial ' + kind + ' category preload failed (' +
            error.runtimeType.toString() + '); using cached categories.',
      );
      return CatalogStore.instance.categories(client.catalogScope, kind);
    }
  }

  Future<T> _retryRequest<T>(
    Future<T> Function() request, {
    int attempts = 3,
  }) async {
    Object? lastError;
    StackTrace? lastStack;
    for (var attempt = 0; attempt < attempts; attempt++) {
      try {
        return await request();
      } catch (error, stack) {
        lastError = error;
        lastStack = stack;
        if (attempt + 1 < attempts) {
          await Future<void>.delayed(
            Duration(milliseconds: 400 * (attempt + 1)),
          );
        }
      }
    }
    Error.throwWithStackTrace(
      lastError ?? StateError('Catalog request failed.'),
      lastStack ?? StackTrace.current,
    );
  }

  Future<int> _preloadBucket<T>(
    String kind,
    String bucket,
    Future<List<T>> Function() fetch,
    Future<bool> Function(List<T> items, int generation) write,
  ) async {
    try {
      final items = await _retryRequest(fetch);
      await write(items, _generation());
      return items.length;
    } catch (error) {
      AppDiagnostics.instance.record(
        'Catalog',
        kind + ' category preload failed (' + error.runtimeType.toString() +
            '); retained cached content.',
      );
      return 0;
    }
  }

  Future<void> _preloadVod(
    XtreamClient client,
    String scope,
    List<Category> categories, {
    required void Function(int done, int total, int count) onProgress,
  }) async {
    if (categories.isEmpty) {
      final count = await _preloadBucket<VodStream>(
        'movie', '*', () => client.vodStreams(null),
        (items, generation) => CatalogStore.instance.replaceVod(
          scope, '*', items, generation: generation,
        ),
      );
      onProgress(1, 1, count);
      return;
    }
    var count = 0;
    const batchSize = 3;
    for (var start = 0; start < categories.length; start += batchSize) {
      final batch = categories.skip(start).take(batchSize).toList();
      final results = await Future.wait(batch.map((category) =>
        _preloadBucket<VodStream>(
          'movie', category.id, () => client.vodStreams(category.id),
          (items, generation) => CatalogStore.instance.replaceVod(
            scope, category.id, items, generation: generation,
          ),
        ),
      ));
      count += results.fold<int>(0, (sum, value) => sum + value);
      onProgress((start + batch.length).clamp(0, categories.length),
          categories.length, count);
      await Future<void>.delayed(Duration.zero);
    }
  }

  Future<void> _preloadSeries(
    XtreamClient client,
    String scope,
    List<Category> categories, {
    required void Function(int done, int total, int count) onProgress,
  }) async {
    if (categories.isEmpty) {
      final count = await _preloadBucket<Series>(
        'series', '*', () => client.series(null),
        (items, generation) => CatalogStore.instance.replaceSeries(
          scope, '*', items, generation: generation,
        ),
      );
      onProgress(1, 1, count);
      return;
    }
    var count = 0;
    const batchSize = 3;
    for (var start = 0; start < categories.length; start += batchSize) {
      final batch = categories.skip(start).take(batchSize).toList();
      final results = await Future.wait(batch.map((category) =>
        _preloadBucket<Series>(
          'series', category.id, () => client.series(category.id),
          (items, generation) => CatalogStore.instance.replaceSeries(
            scope, category.id, items, generation: generation,
          ),
        ),
      ));
      count += results.fold<int>(0, (sum, value) => sum + value);
      onProgress((start + batch.length).clamp(0, categories.length),
          categories.length, count);
      await Future<void>.delayed(Duration.zero);
    }
  }

  Future<void> _preloadLive(
    XtreamClient client,
    String scope,
    List<Category> categories, {
    required void Function(int done, int total, int count) onProgress,
  }) async {
    if (categories.isEmpty) {
      final count = await _preloadBucket<LiveStream>(
        'live', '*', () => client.liveStreams(null),
        (items, generation) => CatalogStore.instance.replaceLive(
          scope, '*', items, generation: generation,
        ),
      );
      onProgress(1, 1, count);
      return;
    }
    var count = 0;
    const batchSize = 3;
    for (var start = 0; start < categories.length; start += batchSize) {
      final batch = categories.skip(start).take(batchSize).toList();
      final results = await Future.wait(batch.map((category) =>
        _preloadBucket<LiveStream>(
          'live', category.id, () => client.liveStreams(category.id),
          (items, generation) => CatalogStore.instance.replaceLive(
            scope, category.id, items, generation: generation,
          ),
        ),
      ));
      count += results.fold<int>(0, (sum, value) => sum + value);
      onProgress((start + batch.length).clamp(0, categories.length),
          categories.length, count);
      await Future<void>.delayed(Duration.zero);
    }
  }

  static int _generation() => DateTime.now().microsecondsSinceEpoch;

  CatalogPage<T> _memoryPage<T>(
    List<T> source, {
    required int offset,
    required int limit,
    required String query,
    required String sort,
    required String Function(T item) name,
    required double Function(T item) rating,
    required int Function(T item) recent,
    required int Function(T item) year,
  }) {
    final normalized = query.trim().toLowerCase();
    final values = source
        .where(
          (item) =>
              normalized.isEmpty ||
              name(item).toLowerCase().contains(normalized),
        )
        .toList();
    int byName(T a, T b) =>
        name(a).toLowerCase().compareTo(name(b).toLowerCase());
    switch (sort) {
      case 'az':
        values.sort(byName);
      case 'za':
        values.sort((a, b) => byName(b, a));
      case 'rating':
        values.sort((a, b) {
          final compared = rating(b).compareTo(rating(a));
          return compared == 0 ? byName(a, b) : compared;
        });
      case 'recent':
        values.sort((a, b) {
          final compared = recent(b).compareTo(recent(a));
          return compared == 0 ? byName(a, b) : compared;
        });
      case 'year':
        values.sort((a, b) {
          final compared = year(b).compareTo(year(a));
          return compared == 0 ? byName(a, b) : compared;
        });
    }
    if (offset >= values.length) {
      return CatalogPage<T>(
        items: const [],
        offset: offset,
        limit: limit,
        hasMore: false,
      );
    }
    final end = (offset + limit).clamp(0, values.length);
    return CatalogPage<T>(
      items: values.sublist(offset, end),
      offset: offset,
      limit: limit,
      hasMore: end < values.length,
    );
  }

  static int _yearValue(String value) =>
      int.tryParse(RegExp(r'(19|20)\d{2}').firstMatch(value)?.group(0) ?? '') ??
      0;

  Future<void> _importAllVod(XtreamClient client, String scope) =>
      _memoized(_allImports, 'movie', () async {
        final generation = _generation();
        final categories = await vod(client, priority: true);
        final items = await _mergeCategories(
          categories,
          (id) => vodStreams(client, id),
          (item) => item.streamId,
        );
        if (items.isEmpty) return;
        await CatalogStore.instance.replaceVod(
          scope,
          '*',
          items,
          generation: generation,
        );
        if (identical(_owner, client)) {
          // Avoid retaining a second copy of the full provider catalog in RAM.
          _vodStreams.remove('*');
          revision.value++;
        }
      });

  Future<void> _importAllSeries(XtreamClient client, String scope) =>
      _memoized(_allImports, 'series', () async {
        final generation = _generation();
        final categories = await series(client, priority: true);
        final items = await _mergeCategories(
          categories,
          (id) => seriesItems(client, id),
          (item) => item.seriesId,
        );
        if (items.isEmpty) return;
        await CatalogStore.instance.replaceSeries(
          scope,
          '*',
          items,
          generation: generation,
        );
        if (identical(_owner, client)) {
          _series.remove('*');
          revision.value++;
        }
      });

  Future<void> _importAllLive(XtreamClient client, String scope) =>
      _memoized(_allImports, 'live', () async {
        final generation = _generation();
        final categories = await live(client, priority: true);
        final items = await _mergeCategories(
          categories,
          (id) => liveStreams(client, id),
          (item) => item.streamId,
        );
        if (items.isEmpty) return;
        await CatalogStore.instance.replaceLive(
          scope,
          '*',
          items,
          generation: generation,
        );
        if (identical(_owner, client)) {
          _liveStreams.remove('*');
          revision.value++;
        }
      });

  Future<List<T>> _mergeCategories<T, K>(
    List<Category> categories,
    Future<List<T>> Function(String categoryId) fetch,
    K Function(T item) identity,
  ) async {
    final unique = <K, T>{};
    const batchSize = 4;
    for (var i = 0; i < categories.length; i += batchSize) {
      final batch = categories.skip(i).take(batchSize);
      final results = await Future.wait(
        batch.map((category) => fetch(category.id).catchError((_) => <T>[])),
      );
      for (final items in results) {
        for (final item in items) {
          unique[identity(item)] = item;
        }
      }
      // Yield between large category batches so navigation/input remains
      // responsive while a full provider index is being assembled.
      await Future<void>.delayed(Duration.zero);
    }
    return unique.values.toList(growable: false);
  }

  static bool _sameCategories(List<Category> a, List<Category> b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i].id != b[i].id || a[i].name != b[i].name) return false;
    }
    return true;
  }

  static bool _sameItems<T>(List<T> a, List<T> b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (_itemSignature(a[i]) != _itemSignature(b[i])) return false;
    }
    return true;
  }

  static String _itemSignature(Object? item) => switch (item) {
    VodStream value =>
      '${value.streamId}|${value.name}|${value.icon}|'
          '${value.categoryId}|${value.containerExtension}|${value.rating}|'
          '${value.sourceScope}|${value.sourceLabel}',
    Series value =>
      '${value.seriesId}|${value.name}|${value.cover}|'
          '${value.categoryId}|${value.rating}|${value.releaseDate}|'
          '${value.sourceScope}|${value.sourceLabel}',
    LiveStream value =>
      '${value.streamId}|${value.name}|${value.icon}|'
          '${value.categoryId}|${value.epgId}|${value.epgName}|'
          '${value.countryCode}|${value.fallbackIcon}|${value.logoSource}|'
          '${value.sourceScope}|${value.sourceLabel}',
    _ => '$item',
  };

  /// Returns the first non-empty result across a few attempts. Empty category
  /// lists are allowed after retrying (plain M3U profiles legitimately have no
  /// movie or series catalog).
  static Future<List<Category>?> _retry(
    Future<List<Category>> Function() fetch,
  ) async {
    for (var attempt = 0; attempt < 3; attempt++) {
      try {
        final result = await fetch();
        if (result.isNotEmpty) return result;
      } catch (error) {
        AppDiagnostics.instance.record('Catalog', 'Category request attempt ${attempt + 1}/3 failed (${error.runtimeType}).');
      }
      if (attempt < 2) {
        await Future<void>.delayed(Duration(milliseconds: 350 * (attempt + 1)));
      }
    }
    return null;
  }

  static Future<T> _memoized<K, T>(
    Map<K, Future<T>> cache,
    K key,
    Future<T> Function() load,
  ) {
    final existing = cache[key];
    if (existing != null) return existing;
    final future = load();
    cache[key] = future;
    future.then<void>(
      (_) {},
      onError: (Object _, StackTrace _) {
        if (identical(cache[key], future)) cache.remove(key);
      },
    );
    return future;
  }
}

class _RequestScheduler {
  _RequestScheduler({required this.maxConcurrent});

  final int maxConcurrent;
  int _active = 0;
  final List<_ScheduledRequest<dynamic>> _priority = [];
  final List<_ScheduledRequest<dynamic>> _normal = [];

  Future<T> run<T>(Future<T> Function() task, {bool priority = false}) {
    final completer = Completer<T>();
    final request = _ScheduledRequest<T>(task, completer);
    (priority ? _priority : _normal).add(request);
    _drain();
    return completer.future;
  }

  void _drain() {
    while (_active < maxConcurrent &&
        (_priority.isNotEmpty || _normal.isNotEmpty)) {
      final request = _priority.isNotEmpty
          ? _priority.removeAt(0)
          : _normal.removeAt(0);
      _active++;
      request.run().whenComplete(() {
        _active--;
        _drain();
      });
    }
  }
}

class _ScheduledRequest<T> {
  _ScheduledRequest(this.task, this.completer);

  final Future<T> Function() task;
  final Completer<T> completer;

  Future<void> run() async {
    try {
      completer.complete(await task());
    } catch (error, stackTrace) {
      completer.completeError(error, stackTrace);
    }
  }
}
