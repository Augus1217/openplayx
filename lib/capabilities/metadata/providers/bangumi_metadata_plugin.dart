import 'dart:async';
import 'dart:convert';
import 'dart:io';

import '../../../core/capabilities/metadata_capability.dart';
import '../../../core/capabilities/source_capability.dart';
import '../../../l10n/l10n.dart';

typedef BangumiRequest = Future<dynamic> Function(
  String method,
  String path, {
  Map<String, String> query,
  Object? body,
});

/// Direct HTTPS transport for Bangumi's public v0 API (no API key required).
class BangumiTransport {
  BangumiTransport({
    Uri? baseUri,
    HttpClient? client,
    this.userAgent = defaultUserAgent,
  }) : baseUri = baseUri ?? defaultBaseUri,
       _client = client ?? (HttpClient()..maxConnectionsPerHost = 2);

  static final Uri defaultBaseUri = Uri.https('api.bgm.tv');
  static const String defaultUserAgent =
      'openplayx/openplayx (https://github.com/openplayx/openplayx)';

  final Uri baseUri;
  final String userAgent;
  final HttpClient _client;
  bool _closed = false;

  Future<dynamic> request(
    String method,
    String path, {
    Map<String, String> query = const {},
    Object? body,
  }) async {
    final normalizedPath = path.startsWith('/') ? path : '/$path';
    final basePath = baseUri.path.endsWith('/')
        ? baseUri.path.substring(0, baseUri.path.length - 1)
        : baseUri.path;
    final uri = baseUri.replace(
      path: '$basePath$normalizedPath',
      queryParameters: query.isEmpty ? null : query,
    );
    final payload = body == null ? null : utf8.encode(jsonEncode(body));
    for (var attempt = 0; attempt < 3; attempt++) {
      if (_closed) {
        throw PluginException('cancelled', appStrings.errQueryCancelled);
      }
      HttpClientRequest? activeRequest;
      try {
        final response =
            await (() async {
              final req = await _client.openUrl(method, uri);
              activeRequest = req;
              req.followRedirects = false;
              req.headers.set('User-Agent', userAgent);
              req.headers.set('Accept', 'application/json');
              if (payload != null) {
                req.headers.set(
                  'Content-Type',
                  'application/json; charset=utf-8',
                );
                req.contentLength = payload.length;
                req.add(payload);
              }
              final res = await req.close();
              final bytes = <int>[];
              await for (final chunk in res) {
                if (bytes.length + chunk.length > 4 * 1024 * 1024) {
                  throw PluginException(
                    'quotaExceeded',
                    appStrings.errBangumiResponseTooLarge,
                  );
                }
                bytes.addAll(chunk);
              }
              return (
                res.statusCode,
                res.headers.value('retry-after'),
                bytes,
              );
            })().timeout(
              const Duration(seconds: 20),
              onTimeout: () {
                activeRequest?.abort();
                throw TimeoutException('bangumi');
              },
            );
        final (status, retryAfter, bytes) = response;
        if (status == 401 || status == 403) {
          throw PluginException('authRequired', appStrings.errBangumiAuth);
        }
        if (status == 404) {
          throw PluginException('notFound', appStrings.errBangumiNotFound);
        }
        if (status == 429 || status >= 500) {
          final delay = int.tryParse(retryAfter ?? '') ?? (1 << attempt);
          if (attempt < 2 && delay <= 10) {
            await Future<void>.delayed(Duration(seconds: delay.clamp(1, 10)));
            continue;
          }
          throw PluginException(
            status == 429 ? 'rateLimited' : 'networkUnavailable',
            status == 429
                ? appStrings.errBangumiRateLimited
                : appStrings.errBangumiUnavailable,
            retryable: true,
          );
        }
        if (status != 200) {
          throw PluginException(
            'providerError',
            appStrings.errBangumiRequestFailed,
          );
        }
        return jsonDecode(utf8.decode(bytes));
      } on PluginException {
        rethrow;
      } on FormatException {
        throw PluginException(
          'invalidMetadata',
          appStrings.errBangumiInvalidResponse,
        );
      } catch (_) {
        if (_closed) {
          throw PluginException('cancelled', appStrings.errQueryCancelled);
        }
        if (attempt == 2) {
          throw PluginException(
            'networkUnavailable',
            appStrings.errBangumiUnreachable,
            retryable: true,
          );
        }
        await Future<void>.delayed(Duration(seconds: 1 << attempt));
      }
    }
    throw StateError('unreachable');
  }

  void close() {
    _closed = true;
    _client.close(force: true);
  }
}

/// Bangumi metadata provider backed by `api.bgm.tv` v0 endpoints.
///
/// Bangumi stores each season as an independent subject connected via
/// `前传`/`续集` relations. This plugin maps a series subject to ordered
/// seasons (`season 1..N`) and season subjects to their episodes (`ep` with
/// `sort` preserved as `absoluteEpisode`).
class BangumiMetadataPlugin implements Plugin, MetadataCapability {
  BangumiMetadataPlugin(this.call, {this.onDispose});

  final BangumiRequest call;
  final void Function()? onDispose;

  static const _pageSize = 20;
  static const _episodePageSize = 100;
  static const _maxEpisodePages = 5;
  static const _maxSeasons = 15;
  static const _allowedImageHosts = {'lain.bgm.tv'};

  static final _staffLinePattern = RegExp(
    r'^\s*(?:(?:脚本|编剧|分镜|演出|作画监督|作画导演|总作画监督|总作监|作监|原画|美术监督|摄影监督|音响监督|制作进行|总导演|导演|监督|剧本|台本|系列构成|コンテ|絵コンテ|作監|総作画監督|総作監|作画監督|シナリオ|構成|演出補佐|アクション作画監督|メカ作画監督|エフェクト作画監督|プロップデザイン)(?:\s*[・／/·&]\s*(?:脚本|编剧|分镜|演出|作画监督|总作画监督|作监|原画|コンテ|絵コンテ|作監|総作画監督|作画監督|シナリオ))*)\s*[:：]',
    caseSensitive: false,
  );

  static final _sideEntryPattern = RegExp(
    r'(?:剧场版|劇場版|电影|映画|总集篇|総集編|\bOVA\b|\bOAD\b|\bSP\b|特别篇|特別編|番外|特典|剧场|movie|film)',
    caseSensitive: false,
  );

  final _searchCache = <String, ({DateTime until, MetadataResult result})>{};
  final _subjectCache = <String, Map<String, dynamic>>{};
  final _relationsCache = <String, List<Map<String, dynamic>>>{};

  @override
  PluginManifest get manifest => const PluginManifest(
    'metadata.bangumi',
    'Bangumi',
    browseExperience: 'none',
    capabilities: ['metadata.lookup'],
  );

  @override
  Set<MetadataAction> get actions => MetadataAction.values.toSet();

  @override
  Future<MetadataResult> lookup(
    MetadataRequest request,
    CallContext context,
  ) async {
    if (request.attachment != null) {
      throw PluginException('invalidInput', appStrings.errBangumiNoAttachments);
    }
    final kind = request.kind;
    final ref = request.ref;
    if (ref != null &&
        (ref.provider != 'bangumi' ||
            !RegExp(r'^\d{1,12}$').hasMatch(ref.id) ||
            ([MediaKind.season, MediaKind.episode].contains(kind) &&
                (ref.season == null ||
                    ref.season! < 0 ||
                    ref.seriesId == null ||
                    !RegExp(r'^\d{1,12}$').hasMatch(ref.seriesId!))) ||
            (kind == MediaKind.episode &&
                (ref.episode == null || ref.episode! < 0)))) {
      throw PluginException('invalidInput', appStrings.errBangumiInvalidIds);
    }

    if (request.action == MetadataAction.search) {
      if (![MediaKind.movie, MediaKind.series].contains(kind)) {
        throw PluginException(
          'invalidInput',
          appStrings.errIdentifySeriesFirst,
        );
      }
      return _search(request);
    }
    if (ref == null) {
      throw PluginException('invalidInput', appStrings.errBangumiRefRequired);
    }
    if (request.action == MetadataAction.alternativeTitles) {
      final subject = await _subject(ref.id);
      return MetadataResult([
        MetadataRecord(
          ref: ref,
          fields: {'alternativeTitles': extractAliases(subject)},
        ),
      ]);
    }
    if (kind == MediaKind.episode) {
      final raw = await call('GET', '/v0/episodes/${ref.id}');
      if (raw is! Map<String, dynamic>) {
        throw PluginException(
          'invalidMetadata',
          appStrings.errBangumiInvalidResponse,
        );
      }
      return MetadataResult([
        _episodeRecord(raw, request.language, ref: ref),
      ]);
    }
    if (kind == MediaKind.season) {
      final subject = await _subject(ref.id);
      final episodes = await _episodes(ref, request.language);
      if (request.action == MetadataAction.children) {
        return MetadataResult(episodes);
      }
      final record = _subjectRecord(
        subject,
        MediaKind.season,
        request.language,
        ref: ref,
        children: episodes,
      );
      return MetadataResult([record]);
    }

    // Movie or Series
    final subject = await _subject(ref.id);
    if (kind == MediaKind.series && request.action == MetadataAction.children) {
      final seasons = await _seasons(ref.id, subject, request.language);
      return MetadataResult(seasons);
    }
    final seasons = kind == MediaKind.series
        ? await _seasons(ref.id, subject, request.language)
        : const <MetadataRecord>[];
    final (directors, cast) = await _credits(ref.id);
    final record = _subjectRecord(
      subject,
      kind,
      request.language,
      ref: ref,
      directors: directors,
      cast: cast,
      children: seasons,
    );
    return MetadataResult([record]);
  }

  Future<MetadataResult> _search(MetadataRequest request) async {
    final offset = (request.page - 1) * _pageSize;
    final query = <String, String>{
      'limit': '$_pageSize',
      'offset': '$offset',
    };
    final filter = <String, dynamic>{
      // 2 = Anime, 6 = Real (live-action TV / movies / tokusatsu).
      'type': [2, 6],
      if (request.year != null)
        'air_date': ['>=${request.year}-01-01', '<=${request.year}-12-31'],
    };
    final body = <String, dynamic>{
      'keyword': request.query!.trim(),
      'filter': filter,
    };
    final key = jsonEncode([
      request.kind.name,
      request.language,
      query,
      body,
    ]);
    final cached = _searchCache[key];
    if (cached != null && cached.until.isAfter(DateTime.now())) {
      return cached.result;
    }
    final raw = await call(
      'POST',
      '/v0/search/subjects',
      query: query,
      body: body,
    );
    if (raw is! Map<String, dynamic>) {
      throw PluginException(
        'invalidMetadata',
        appStrings.errBangumiInvalidResponse,
      );
    }
    final data = (raw['data'] as List? ?? const <dynamic>[])
        .whereType<Map<String, dynamic>>()
        .toList();
    final total = (raw['total'] as num?)?.toInt() ?? data.length;
    final records = [
      for (final item in data)
        if (_hasValidIdentity(item))
          _subjectRecord(item, request.kind, request.language),
    ];
    final result = MetadataResult(
      records,
      nextPage: offset + data.length < total && data.isNotEmpty
          ? request.page + 1
          : null,
    );
    if (_searchCache.length >= 100) {
      _searchCache.remove(_searchCache.keys.first);
    }
    _searchCache[key] = (
      until: DateTime.now().add(
        Duration(seconds: result.records.isEmpty ? 15 : 120),
      ),
      result: result,
    );
    return result;
  }

  Future<Map<String, dynamic>> _subject(String id) async {
    final cached = _subjectCache[id];
    if (cached != null) return cached;
    final raw = await call('GET', '/v0/subjects/$id');
    if (raw is! Map<String, dynamic>) {
      throw PluginException(
        'invalidMetadata',
        appStrings.errBangumiInvalidResponse,
      );
    }
    if (_subjectCache.length >= 200) {
      _subjectCache.remove(_subjectCache.keys.first);
    }
    return _subjectCache[id] = raw;
  }

  Future<List<Map<String, dynamic>>> _relations(String id) async {
    final cached = _relationsCache[id];
    if (cached != null) return cached;
    try {
      final raw = await call('GET', '/v0/subjects/$id/subjects');
      final list = raw is List
          ? raw.whereType<Map<String, dynamic>>().toList()
          : const <Map<String, dynamic>>[];
      if (_relationsCache.length >= 200) {
        _relationsCache.remove(_relationsCache.keys.first);
      }
      return _relationsCache[id] = list;
    } on PluginException catch (e) {
      if (e.code == 'notFound') return const [];
      rethrow;
    }
  }

  Future<List<MetadataRecord>> _seasons(
    String seriesId,
    Map<String, dynamic> firstSubject,
    String language,
  ) async {
    final subjectType = (firstSubject['type'] as num?)?.toInt() ?? 2;
    final visited = <String>{seriesId};
    final seasons = <MetadataRecord>[
      _subjectRecord(
        firstSubject,
        MediaKind.season,
        language,
        ref: MetadataRef(
          'bangumi',
          MediaKind.season,
          seriesId,
          seriesId: seriesId,
          season: 1,
        ),
      ),
    ];

    var currentId = seriesId;
    while (seasons.length < _maxSeasons) {
      final rels = await _relations(currentId);
      final sequels = rels.where((r) {
        final id = r['id']?.toString();
        return id != null &&
            RegExp(r'^\d{1,12}$').hasMatch(id) &&
            !visited.contains(id) &&
            r['relation'] == '续集' &&
            ((r['type'] as num?)?.toInt() ?? subjectType) == subjectType;
      }).toList();
      if (sequels.isEmpty) break;
      sequels.sort((a, b) {
        final aSide = _looksSideEntry(a) ? 1 : 0;
        final bSide = _looksSideEntry(b) ? 1 : 0;
        if (aSide != bSide) return aSide.compareTo(bSide);
        return ((a['id'] as num?)?.toInt() ?? 0).compareTo(
          (b['id'] as num?)?.toInt() ?? 0,
        );
      });
      final next = sequels.first;
      final nextId = '${next['id']}';
      visited.add(nextId);
      final seasonNumber = seasons.length + 1;
      seasons.add(
        _subjectRecord(
          next,
          MediaKind.season,
          language,
          ref: MetadataRef(
            'bangumi',
            MediaKind.season,
            nextId,
            seriesId: seriesId,
            season: seasonNumber,
          ),
        ),
      );
      currentId = nextId;
    }
    return seasons;
  }

  static bool _looksSideEntry(Map<String, dynamic> item) {
    final name = '${item['name'] ?? ''} ${item['name_cn'] ?? ''}';
    return _sideEntryPattern.hasMatch(name);
  }

  Future<List<MetadataRecord>> _episodes(
    MetadataRef seasonRef,
    String language,
  ) async {
    final episodes = <MetadataRecord>[];
    var offset = 0;
    for (var page = 0; page < _maxEpisodePages; page++) {
      final raw = await call(
        'GET',
        '/v0/episodes',
        query: {
          'subject_id': seasonRef.id,
          'type': '0',
          'limit': '$_episodePageSize',
          'offset': '$offset',
        },
      );
      if (raw is! Map<String, dynamic>) {
        throw PluginException(
          'invalidMetadata',
          appStrings.errBangumiInvalidResponse,
        );
      }
      final data = (raw['data'] as List? ?? const <dynamic>[])
          .whereType<Map<String, dynamic>>()
          .toList();
      for (final item in data) {
        if (item['id'] == null) continue;
        final ep = (item['ep'] as num?)?.toInt();
        final sort = (item['sort'] as num?)?.toInt();
        final episodeNumber = ep != null && ep > 0 ? ep : sort;
        if (episodeNumber == null || episodeNumber < 0) continue;
        episodes.add(
          _episodeRecord(
            item,
            language,
            ref: MetadataRef(
              'bangumi',
              MediaKind.episode,
              '${item['id']}',
              seriesId: seasonRef.seriesId ?? seasonRef.id,
              season: seasonRef.season ?? 1,
              episode: episodeNumber,
            ),
          ),
        );
      }
      final total = (raw['total'] as num?)?.toInt() ?? data.length;
      offset += data.length;
      if (data.isEmpty || offset >= total) break;
    }
    return episodes;
  }

  Future<(List<String>, List<Map<String, dynamic>>)> _credits(String id) async {
    final directors = <String>[];
    final cast = <Map<String, dynamic>>[];
    try {
      final rawPersons = await call('GET', '/v0/subjects/$id/persons');
      if (rawPersons is List) {
        const directorRoles = {'导演', '总导演', '监督', '总监督'};
        for (final p in rawPersons.whereType<Map<String, dynamic>>()) {
          final relation = p['relation'] as String? ?? '';
          final name = (p['name'] as String?)?.trim() ?? '';
          if (name.isNotEmpty &&
              directorRoles.contains(relation) &&
              !directors.contains(name)) {
            directors.add(name);
          }
        }
      }
    } on PluginException {
      // Optional enrichment: text details remain usable without credits.
    }
    try {
      final rawChars = await call('GET', '/v0/subjects/$id/characters');
      if (rawChars is List) {
        for (final c in rawChars.whereType<Map<String, dynamic>>().take(50)) {
          final role = (c['name'] as String?)?.trim() ?? '';
          final actors = (c['actors'] as List? ?? const <dynamic>[])
              .whereType<Map<String, dynamic>>();
          for (final a in actors) {
            final name = (a['name'] as String?)?.trim() ?? '';
            if (name.isEmpty) continue;
            final profile = _imageUrl(
              (a['images'] as Map?)?['medium'] ??
                  (a['images'] as Map?)?['large'],
            );
            cast.add({
              'name': name,
              if (role.isNotEmpty) 'role': role,
              if (profile != null) 'profile': profile,
            });
          }
        }
      }
    } on PluginException {
      // Optional enrichment: text details remain usable without cast.
    }
    return (directors, cast);
  }

  static bool _hasValidIdentity(Map<String, dynamic> j) {
    final id = j['id'];
    final name = (j['name'] as String?)?.trim() ?? '';
    final nameCn = (j['name_cn'] as String?)?.trim() ?? '';
    return id != null && (name.isNotEmpty || nameCn.isNotEmpty);
  }

  static String _pickTitle(
    Map<String, dynamic> j,
    String language, {
    String? fallback,
  }) {
    final cn = (j['name_cn'] as String?)?.trim() ?? '';
    final orig = (j['name'] as String?)?.trim() ?? '';
    if (language.toLowerCase().startsWith('zh')) {
      if (cn.isNotEmpty) return cn;
      if (orig.isNotEmpty) return orig;
    } else {
      if (orig.isNotEmpty) return orig;
      if (cn.isNotEmpty) return cn;
    }
    return fallback ?? '';
  }

  static String? _imageUrl(Object? raw) {
    if (raw is! String || raw.trim().isEmpty) return null;
    final uri = Uri.tryParse(raw.trim());
    if (uri == null ||
        uri.scheme != 'https' ||
        !_allowedImageHosts.contains(uri.host) ||
        uri.userInfo.isNotEmpty ||
        uri.hasFragment ||
        (uri.hasPort && uri.port != 443)) {
      return null;
    }
    // Strip optional cache-busting query string (e.g. ?r=123456) so ArtworkService
    // keeps strict query-free remote URL validation.
    return uri.replace(query: '').toString().replaceFirst(RegExp(r'\?$'), '');
  }

  /// Extracts Chinese name, native name, and all `别名` entries (including romaji
  /// and English names) from a Bangumi subject payload.
  static List<String> extractAliases(Map<String, dynamic> subject) {
    final result = <String>{};
    void add(Object? value) {
      if (value is String) {
        final trimmed = value.trim();
        if (trimmed.isNotEmpty) result.add(trimmed);
      }
    }

    add(subject['name']);
    add(subject['name_cn']);
    final infobox = subject['infobox'];
    if (infobox is List) {
      for (final entry in infobox.whereType<Map<String, dynamic>>()) {
        final key = (entry['key'] as String?)?.trim();
        if (key != '别名' && key != '中文名') continue;
        final value = entry['value'];
        if (value is String) {
          add(value);
        } else if (value is List) {
          for (final item in value) {
            if (item is Map) {
              add(item['v']);
            } else {
              add(item);
            }
          }
        }
      }
    }
    return result.toList();
  }

  /// Removes leading and trailing staff-credit lines (脚本/分镜/演出/コンテ/作監...)
  /// that Bangumi episode descriptions commonly include.
  static String? cleanEpisodeDescription(String? raw) {
    if (raw == null) return null;
    final normalized = raw.replaceAll('\r\n', '\n').replaceAll('\r', '\n');
    final lines = normalized.split('\n');
    var start = 0;
    while (start < lines.length) {
      final line = lines[start].trim();
      if (line.isEmpty || _staffLinePattern.hasMatch(line)) {
        start++;
      } else {
        break;
      }
    }
    var end = lines.length;
    while (end > start) {
      final line = lines[end - 1].trim();
      if (line.isEmpty || _staffLinePattern.hasMatch(line)) {
        end--;
      } else {
        break;
      }
    }
    final cleaned = lines.sublist(start, end).join('\n').trim();
    return cleaned.isEmpty ? null : cleaned;
  }

  MetadataRecord _subjectRecord(
    Map<String, dynamic> j,
    MediaKind kind,
    String language, {
    MetadataRef? ref,
    List<String> directors = const [],
    List<Map<String, dynamic>> cast = const [],
    List<MetadataRecord> children = const [],
  }) {
    final title = _pickTitle(j, language);
    if (j['id'] == null ||
        title.isEmpty ||
        (ref != null && '${j['id']}' != ref.id)) {
      throw PluginException(
        'invalidMetadata',
        appStrings.errBangumiInvalidIdentity,
      );
    }
    ref ??= MetadataRef('bangumi', kind, '${j['id']}');
    final date = (j['date'] as String?)?.trim();
    final fields = <String, dynamic>{'kind': kind.name};
    void set(String k, dynamic v) {
      if (v != null && v != '' && v != const <dynamic>[]) fields[k] = v;
    }

    set('title', title);
    set('originalTitle', (j['name'] as String?)?.trim());
    final summary = (j['summary'] as String?)
        ?.replaceAll('\r\n', '\n')
        .replaceAll('\r', '\n')
        .trim();
    set('overview', summary);
    set(
      'year',
      date != null && date.length >= 4
          ? int.tryParse(date.substring(0, 4))
          : null,
    );
    set('airDate', date);
    set('season', ref.season);

    final metaTags = (j['meta_tags'] as List? ?? const <dynamic>[])
        .whereType<String>()
        .map((t) => t.trim())
        .where((t) => t.isNotEmpty)
        .toList();
    if (metaTags.isNotEmpty) {
      fields['genres'] = metaTags.take(8).toList();
    } else {
      final tags = [
        for (final t in (j['tags'] as List? ?? const <dynamic>[]).take(8))
          if (t is Map &&
              t['name'] is String &&
              (t['name'] as String).trim().isNotEmpty)
            (t['name'] as String).trim(),
      ];
      if (tags.isNotEmpty) fields['genres'] = tags;
    }

    final rating = j['rating'];
    final ratingTotal = rating is Map ? (rating['total'] as num?)?.toInt() : 0;
    final ratingScore = rating is Map ? (rating['score'] as num?)?.toDouble() : null;
    if (ratingTotal != null && ratingTotal > 0 && ratingScore != null && ratingScore > 0) {
      fields['ratings'] = {
        'bangumi': {
          'value': ratingScore,
          'max': 10,
          'votes': ratingTotal,
        },
      };
    }

    final popularity = _popularityOf(j, ratingTotal ?? 0);
    if (popularity > 0) fields['popularity'] = popularity;

    if (directors.isNotEmpty) fields['directors'] = directors;
    if (cast.isNotEmpty) fields['cast'] = cast;

    final art = <ArtworkDescriptor>[];
    final images = j['images'];
    final coverUrl = _imageUrl(
      images is Map
          ? (images['large'] ??
                images['common'] ??
                images['medium'] ??
                j['image'])
          : j['image'],
    );
    if (coverUrl != null) {
      art.add(
        ArtworkDescriptor(
          id: 'bangumi:poster:${ref.id}',
          type: 'poster',
          remote: Uri.parse(coverUrl),
        ),
      );
    }

    return MetadataRecord(
      ref: ref,
      fields: fields,
      language: language,
      artwork: art,
      children: children,
    );
  }

  static double _popularityOf(Map<String, dynamic> j, int ratingTotal) {
    final collection = j['collection'];
    if (collection is Map) {
      var sum = 0;
      for (final key in const ['wish', 'collect', 'doing', 'on_hold', 'dropped']) {
        final v = collection[key];
        if (v is num) sum += v.toInt();
      }
      if (sum > 0) return sum.toDouble();
    }
    return ratingTotal.toDouble();
  }

  MetadataRecord _episodeRecord(
    Map<String, dynamic> j,
    String language, {
    required MetadataRef ref,
  }) {
    if (j['id'] == null || '${j['id']}' != ref.id) {
      throw PluginException(
        'invalidMetadata',
        appStrings.errBangumiInvalidIdentity,
      );
    }
    final ep = (j['ep'] as num?)?.toInt();
    final sort = (j['sort'] as num?)?.toInt();
    final episodeNumber = ref.episode ?? (ep != null && ep > 0 ? ep : sort);
    final fallbackTitle = episodeNumber == null
        ? 'Episode ${ref.id}'
        : (language.toLowerCase().startsWith('zh')
              ? '第 $episodeNumber 集'
              : 'Episode $episodeNumber');
    final title = _pickTitle(j, language, fallback: fallbackTitle);
    final fields = <String, dynamic>{
      'kind': MediaKind.episode.name,
      'title': title,
    };
    void set(String k, dynamic v) {
      if (v != null && v != '' && v != const <dynamic>[]) fields[k] = v;
    }

    set('originalTitle', (j['name'] as String?)?.trim());
    set('overview', cleanEpisodeDescription(j['desc'] as String?));
    final airDate = (j['airdate'] as String?)?.trim();
    set('airDate', airDate);
    set(
      'year',
      airDate != null && airDate.length >= 4
          ? int.tryParse(airDate.substring(0, 4))
          : null,
    );
    set('season', ref.season);
    set('episode', episodeNumber);
    if (sort != null && sort > 0 && sort != episodeNumber) {
      fields['absoluteEpisode'] = sort;
    }
    final durationSeconds = (j['duration_seconds'] as num?)?.toInt();
    if (durationSeconds != null && durationSeconds > 0) {
      fields['runtime'] = (durationSeconds / 60).round().clamp(1, 10000);
    }
    return MetadataRecord(
      ref: ref,
      fields: fields,
      language: language,
    );
  }

  @override
  Future<void> dispose() async => onDispose?.call();
}
