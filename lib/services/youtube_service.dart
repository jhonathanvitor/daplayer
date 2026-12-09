import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:youtube_explode_dart/youtube_explode_dart.dart' hide Playlist;
import '../models/track.dart';
import '../models/playlist.dart';

class _StreamCacheEntry {
  final Uri url;
  final int totalBytes;
  final String mimeType;
  final DateTime createdAt;

  _StreamCacheEntry({
    required this.url,
    required this.totalBytes,
    required this.mimeType,
    required this.createdAt,
  });

  bool get isExpired => DateTime.now().difference(createdAt).inMinutes >= 20;
}

class YouTubeService {
  final YoutubeExplode _yt = YoutubeExplode();
  final Map<String, List<String>> _suggestionsCache = {};
  static final Map<String, _StreamCacheEntry> _streamCache = {};
  static HttpServer? _proxyServer;
  static final HttpClient _upstreamHttpClient = HttpClient()
    ..connectionTimeout = const Duration(seconds: 10)
    ..idleTimeout = const Duration(seconds: 30);

  /// Extrai o ID do vídeo de uma URL ou ID solto
  static String? extractVideoId(String input) {
    try {
      return VideoId(input.trim()).value;
    } catch (_) {
      final regExp = RegExp(r'(?:v=|\/)([0-9A-Za-z_-]{11})(?:\?|&|/|$)');
      final match = regExp.firstMatch(input.trim());
      return match?.group(1);
    }
  }

  /// Extrai o ID da playlist de uma URL ou ID solto
  static String? extractPlaylistId(String input) {
    try {
      return PlaylistId(input.trim()).value;
    } catch (_) {
      final regExp = RegExp(r'[?&]list=([a-zA-Z0-9_-]+)');
      final match = regExp.firstMatch(input.trim());
      return match?.group(1);
    }
  }

  /// Verifica se uma string é um link do YouTube
  static bool isYouTubeUrl(String input) {
    final text = input.trim().toLowerCase();
    return text.contains('youtube.com') || text.contains('youtu.be');
  }

  /// Converte string de duração (ex: '3:45' ou '1:02:30') em Duration com segurança
  static Duration _parseDurationString(String text) {
    try {
      final parts = text.trim().split(':');
      if (parts.length == 2) {
        final m = int.parse(parts[0]);
        final s = int.parse(parts[1]);
        return Duration(minutes: m, seconds: s);
      } else if (parts.length == 3) {
        final h = int.parse(parts[0]);
        final m = int.parse(parts[1]);
        final s = int.parse(parts[2]);
        return Duration(hours: h, minutes: m, seconds: s);
      }
    } catch (_) {}
    return Duration.zero;
  }

  /// Retorna sugestões de autocompletar do YouTube em tempo real conforme o usuário digita
  Future<List<String>> getSearchSuggestions(String query) async {
    final cleanQuery = query.trim();
    if (cleanQuery.isEmpty ||
        isYouTubeUrl(cleanQuery) ||
        cleanQuery.startsWith('http://') ||
        cleanQuery.startsWith('https://')) {
      return [];
    }

    final cacheKey = cleanQuery.toLowerCase();
    final cached = _suggestionsCache[cacheKey];
    if (cached != null) return cached;

    try {
      final url = Uri.https(
        'suggestqueries.google.com',
        '/complete/search',
        {
          'client': 'firefox',
          'ds': 'yt',
          'hl': 'pt',
          'gl': 'BR',
          'ie': 'utf-8',
          'oe': 'utf-8',
          'q': cleanQuery,
        },
      );

      final response = await http
          .get(
            url,
            headers: {
              'User-Agent':
                  'Mozilla/5.0 (X11; Linux x86_64; rv:128.0) Gecko/20100101 Firefox/128.0',
            },
          )
          .timeout(const Duration(seconds: 3));

      if (response.statusCode == 200) {
        final decodedBody = utf8.decode(response.bodyBytes, allowMalformed: true);
        final data = json.decode(decodedBody);
        if (data is List && data.length >= 2 && data[1] is List) {
          final seen = <String>{};
          final suggestions = <String>[];
          for (final item in data[1] as List) {
            final text = item.toString().trim();
            if (text.isEmpty) continue;
            final lower = text.toLowerCase();
            if (seen.add(lower)) {
              suggestions.add(text);
              if (suggestions.length >= 10) break;
            }
          }
          if (_suggestionsCache.length >= 80) {
            _suggestionsCache.remove(_suggestionsCache.keys.first);
          }
          _suggestionsCache[cacheKey] = suggestions;
          return suggestions;
        }
      }
    } catch (e) {
      debugPrint('Aviso ao buscar sugestões de pesquisa: $e');
    }

    return [];
  }

  /// Busca músicas ou coletâneas no YouTube usando Innertube API com fallback
  Future<List<Track>> search(String query) async {
    final cleanQuery = query.trim();
    if (cleanQuery.isEmpty) return [];

    // 1. Busca nativa via Innertube API (rápida, sem problemas de parsing ou locale)
    try {
      final url = Uri.parse('https://www.youtube.com/youtubei/v1/search?prettyPrint=false');
      final body = json.encode({
        'context': {
          'client': {
            'clientName': 'WEB',
            'clientVersion': '2.20240101.00.00',
            'hl': 'pt',
            'gl': 'BR',
          }
        },
        'query': cleanQuery,
        'params': 'EgIQAQ%3D%3D', // Filtro: Vídeos
      });

      final response = await http.post(
        url,
        headers: {
          'Content-Type': 'application/json',
          'User-Agent': 'Mozilla/5.0 (X11; Linux x86_64; rv:128.0) Gecko/20100101 Firefox/128.0',
        },
        body: body,
      );

      if (response.statusCode == 200) {
        final data = json.decode(response.body) as Map<String, dynamic>;
        final contents = data['contents']?['twoColumnSearchResultsRenderer']?['primaryContents']?['sectionListRenderer']?['contents'];
        if (contents is List) {
          final tracks = <Track>[];
          for (final section in contents) {
            final itemSection = section['itemSectionRenderer']?['contents'];
            if (itemSection is List) {
              for (final item in itemSection) {
                final vr = item['videoRenderer'];
                if (vr != null) {
                  final videoId = vr['videoId'] as String?;
                  if (videoId == null || videoId.isEmpty) continue;

                  final title = (vr['title']?['runs']?[0]?['text'] ?? vr['title']?['simpleText'] ?? '') as String;
                  final author = (vr['ownerText']?['runs']?[0]?['text'] ?? vr['longBylineText']?['runs']?[0]?['text'] ?? '') as String;
                  final durationStr = (vr['lengthText']?['simpleText'] ?? vr['lengthText']?['runs']?[0]?['text'] ?? '') as String;

                  // Se for transmissão ao vivo ativa (sem duração definida), ignora
                  final isLive = vr['badges']?.toString().contains('LIVE') == true || durationStr.isEmpty;
                  if (isLive) continue;

                  final duration = _parseDurationString(durationStr);

                  tracks.add(
                    Track(
                      id: videoId,
                      title: title,
                      artist: author,
                      thumbnailUrl: 'https://i.ytimg.com/vi/$videoId/hqdefault.jpg',
                      duration: duration,
                    ),
                  );
                }
              }
            }
          }
          if (tracks.isNotEmpty) {
            return tracks;
          }
        }
      }
    } catch (e) {
      debugPrint('Aviso: busca via Innertube falhou ($e), tentando fallback...');
    }

    // 2. Fallback via YoutubeExplode
    try {
      final searchList = await _yt.search.search(cleanQuery);
      final tracks = <Track>[];

      for (final video in searchList) {
        if (video.duration == null) continue;

        tracks.add(
          Track(
            id: video.id.value,
            title: video.title,
            artist: video.author,
            thumbnailUrl: video.thumbnails.highResUrl,
            duration: video.duration ?? Duration.zero,
          ),
        );
      }
      return tracks;
    } catch (e) {
      debugPrint('Erro na busca do YouTube: $e');
      return [];
    }
  }

  /// Obtém os dados de uma música pelo link direto ou ID (Sem necessidade de login)
  Future<Track?> getTrackFromUrl(String urlOrId) async {
    final videoId = extractVideoId(urlOrId);
    if (videoId == null) return null;

    try {
      final video = await _yt.videos.get(videoId);
      return Track(
        id: video.id.value,
        title: video.title,
        artist: video.author,
        thumbnailUrl: video.thumbnails.highResUrl,
        duration: video.duration ?? Duration.zero,
      );
    } catch (e) {
      debugPrint('Erro ao obter música do link $urlOrId: $e');
      return null;
    }
  }

  /// Importa uma playlist pública/não-listada do YouTube pelo link sem precisar de login
  Future<Playlist?> importPlaylistFromUrl(String playlistUrl) async {
    final playlistId = extractPlaylistId(playlistUrl);
    if (playlistId == null) return null;

    try {
      final ytPlaylist = await _yt.playlists.get(playlistId);
      final tracks = <Track>[];

      await for (final video in _yt.playlists.getVideos(playlistId)) {
        if (video.duration == null) continue;
        tracks.add(
          Track(
            id: video.id.value,
            title: video.title,
            artist: video.author,
            thumbnailUrl: video.thumbnails.highResUrl,
            duration: video.duration ?? Duration.zero,
          ),
        );
      }

      return Playlist(
        id: 'pl_imported_${DateTime.now().millisecondsSinceEpoch}',
        name: ytPlaylist.title.trim().isNotEmpty ? ytPlaylist.title : 'Coletânea Importada',
        description: ytPlaylist.description,
        tracks: tracks,
      );
    } catch (e) {
      debugPrint('Erro ao importar playlist do link $playlistUrl: $e');
      return null;
    }
  }

  static const String _visionUserAgent =
      'Mozilla/5.0 (Macintosh; Intel Mac OS X 15_7_3) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/26.0 Safari/605.1.15';

  static final _visionClient = YoutubeApiClient({
    'context': {
      'client': {
        'clientName': 'VISIONOS',
        'clientVersion': '1.02',
        'deviceMake': 'Apple',
        'deviceModel': 'RealityDevice17,1',
        'userAgent': _visionUserAgent,
        'osName': 'visionOS',
        'osVersion': '26.5.23O471',
        'hl': 'en',
        'gl': 'US',
        'timeZone': 'UTC',
        'utcOffsetMinutes': 0,
      }
    }
  }, 'https://www.youtube.com/youtubei/v1/player?key=AIzaSyB-63vPrdThhKuerbB2N_l7Kwwcxj6yUAc&prettyPrint=false');

  /// Seleciona o melhor stream de áudio, priorizando M4A (audio/mp4, itag 140)
  /// por possuir decodificação de hardware nativa e indexação rápida no Android
  AudioOnlyStreamInfo _selectBestAudioStream(Iterable<AudioOnlyStreamInfo> audioList) {
    final mp4Streams = audioList
        .where((s) => s.codec.mimeType.toLowerCase().contains('mp4'))
        .toList();
    if (mp4Streams.isNotEmpty) {
      final itag140 = mp4Streams.where((s) => s.tag == 140).toList();
      if (itag140.isNotEmpty) {
        return itag140.first;
      }
      mp4Streams.sort((a, b) => b.bitrate.bitsPerSecond.compareTo(a.bitrate.bitsPerSecond));
      return mp4Streams.first;
    }
    return audioList.withHighestBitrate();
  }

  Future<_StreamCacheEntry?> _resolveStreamEntry(String videoId, {bool forceRefresh = false}) async {
    if (!forceRefresh) {
      final cached = _streamCache[videoId];
      if (cached != null && !cached.isExpired) {
        return cached;
      }
    }

    // 1. Tenta via cliente VISIONOS (sem bloqueio 403 / PoToken)
    try {
      final manifest = await _yt.videos.streamsClient.getManifest(
        videoId,
        ytClients: [_visionClient],
      );
      final audioList = manifest.audioOnly;
      if (audioList.isNotEmpty) {
        final chosen = _selectBestAudioStream(audioList);
        final entry = _StreamCacheEntry(
          url: chosen.url,
          totalBytes: chosen.size.totalBytes,
          mimeType: chosen.codec.mimeType,
          createdAt: DateTime.now(),
        );
        _streamCache[videoId] = entry;
        return entry;
      }
    } catch (e) {
      debugPrint('Aviso: falha com cliente VISIONOS para $videoId: $e. Tentando padrão...');
    }

    // 2. Fallback para cliente padrão
    try {
      final manifest = await _yt.videos.streamsClient.getManifest(videoId);
      final audioList = manifest.audioOnly;
      if (audioList.isNotEmpty) {
        final chosen = _selectBestAudioStream(audioList);
        final entry = _StreamCacheEntry(
          url: chosen.url,
          totalBytes: chosen.size.totalBytes,
          mimeType: chosen.codec.mimeType,
          createdAt: DateTime.now(),
        );
        _streamCache[videoId] = entry;
        return entry;
      }
    } catch (e) {
      debugPrint('Erro ao extrair áudio de $videoId: $e');
    }
    return null;
  }

  /// Inicia um proxy HTTP local em loopback que força requisições Range em blocos,
  /// eliminando o throttling de ~30 KB/s do YouTube quando o ExoPlayer omite o header Range.
  Future<HttpServer?> _ensureProxyServer() async {
    if (_proxyServer != null) return _proxyServer;
    try {
      final server = await HttpServer.bind(
        InternetAddress.loopbackIPv4,
        0,
        shared: true,
      );
      _proxyServer = server;
      server.listen(
        _handleProxyRequest,
        onError: (e) => debugPrint('Erro no proxy de áudio: $e'),
      );
      return server;
    } catch (e) {
      debugPrint('Não foi possível iniciar proxy local: $e');
      return null;
    }
  }

  Future<void> _handleProxyRequest(HttpRequest request) async {
    try {
      final segments = request.uri.pathSegments;
      if (segments.length < 2 || segments[0] != 'stream') {
        request.response.statusCode = HttpStatus.notFound;
        await request.response.close();
        return;
      }

      final videoId = segments[1];
      var entry = await _resolveStreamEntry(videoId);
      if (entry == null || entry.totalBytes <= 0) {
        request.response.statusCode = HttpStatus.badGateway;
        await request.response.close();
        return;
      }

      final totalBytes = entry.totalBytes;
      int start = 0;
      int end = totalBytes - 1;
      bool hasRange = false;

      final rangeHeader = request.headers.value(HttpHeaders.rangeHeader);
      if (rangeHeader != null && rangeHeader.startsWith('bytes=')) {
        hasRange = true;
        final parts = rangeHeader.substring(6).split('-');
        if (parts.isNotEmpty && parts[0].isNotEmpty) {
          start = int.tryParse(parts[0]) ?? 0;
        }
        if (parts.length > 1 && parts[1].isNotEmpty) {
          end = int.tryParse(parts[1]) ?? (totalBytes - 1);
        }
      }

      start = start.clamp(0, totalBytes - 1);
      end = end.clamp(start, totalBytes - 1);
      final contentLength = end - start + 1;

      request.response.statusCode =
          hasRange ? HttpStatus.partialContent : HttpStatus.ok;
      request.response.headers.set(HttpHeaders.contentTypeHeader, entry.mimeType);
      request.response.headers.set(HttpHeaders.acceptRangesHeader, 'bytes');
      request.response.headers.set(HttpHeaders.contentLengthHeader, contentLength);
      if (hasRange) {
        request.response.headers.set(
          HttpHeaders.contentRangeHeader,
          'bytes $start-$end/$totalBytes',
        );
      }

      if (request.method == 'HEAD') {
        await request.response.close();
        return;
      }

      // Baixa em blocos de 512 KB com header Range explícito para velocidade máxima sem throttling
      const int chunkSize = 512 * 1024;
      int current = start;
      bool refreshedOnce = false;

      while (current <= end) {
        final chunkEnd = (current + chunkSize - 1).clamp(current, end);
        final upstreamReq = await _upstreamHttpClient.getUrl(entry!.url);
        upstreamReq.headers.set(HttpHeaders.userAgentHeader, _visionUserAgent);
        upstreamReq.headers.set(HttpHeaders.rangeHeader, 'bytes=$current-$chunkEnd');
        final upstreamResp = await upstreamReq.close();

        if (upstreamResp.statusCode == HttpStatus.forbidden && !refreshedOnce) {
          refreshedOnce = true;
          await upstreamResp.drain<void>();
          entry = await _resolveStreamEntry(videoId, forceRefresh: true);
          if (entry == null) break;
          continue;
        }

        if (upstreamResp.statusCode != HttpStatus.partialContent &&
            upstreamResp.statusCode != HttpStatus.ok) {
          await upstreamResp.drain<void>();
          break;
        }

        int receivedInChunk = 0;
        await for (final data in upstreamResp) {
          request.response.add(data);
          receivedInChunk += data.length;
        }
        await request.response.flush();

        if (receivedInChunk <= 0) break;
        current += receivedInChunk;
      }
    } catch (_) {
      // Cliente (ExoPlayer) fechou a conexão ao buscar/trocar de faixa
    } finally {
      try {
        await request.response.close();
      } catch (_) {}
    }
  }

  /// Obtém a URL de stream de áudio otimizada (via proxy local anti-throttling)
  Future<String?> getAudioOnlyStreamUrl(String videoId) async {
    final entry = await _resolveStreamEntry(videoId);
    if (entry == null) return null;

    final server = await _ensureProxyServer();
    if (server != null) {
      return 'http://127.0.0.1:${server.port}/stream/$videoId';
    }
    return entry.url.toString();
  }

  /// Baixa o áudio completo da música para um arquivo local em blocos de 512 KB (sem throttling)
  Future<bool> downloadAudioToFile(
    String videoId,
    File destinationFile, {
    void Function(double progress)? onProgress,
  }) async {
    var entry = await _resolveStreamEntry(videoId);
    if (entry == null || entry.totalBytes <= 0) return false;

    final tempFile = File('${destinationFile.path}.part');
    IOSink? sink;
    try {
      await destinationFile.parent.create(recursive: true);
      if (await tempFile.exists()) {
        await tempFile.delete();
      }
      sink = tempFile.openWrite();

      final totalBytes = entry.totalBytes;
      const int chunkSize = 512 * 1024;
      int current = 0;
      bool refreshedOnce = false;

      while (current < totalBytes) {
        final chunkEnd = (current + chunkSize - 1).clamp(current, totalBytes - 1);
        final upstreamReq = await _upstreamHttpClient.getUrl(entry!.url);
        upstreamReq.headers.set(HttpHeaders.userAgentHeader, _visionUserAgent);
        upstreamReq.headers.set(HttpHeaders.rangeHeader, 'bytes=$current-$chunkEnd');
        final upstreamResp = await upstreamReq.close();

        if (upstreamResp.statusCode == HttpStatus.forbidden && !refreshedOnce) {
          refreshedOnce = true;
          await upstreamResp.drain<void>();
          entry = await _resolveStreamEntry(videoId, forceRefresh: true);
          if (entry == null) {
            await sink.close();
            return false;
          }
          continue;
        }

        if (upstreamResp.statusCode != HttpStatus.partialContent &&
            upstreamResp.statusCode != HttpStatus.ok) {
          await upstreamResp.drain<void>();
          await sink.close();
          return false;
        }

        int receivedInChunk = 0;
        await for (final data in upstreamResp) {
          sink.add(data);
          receivedInChunk += data.length;
          final totalReceived = current + receivedInChunk;
          onProgress?.call((totalReceived / totalBytes).clamp(0.0, 1.0));
        }

        if (receivedInChunk <= 0) break;
        current += receivedInChunk;
      }

      await sink.flush();
      await sink.close();
      sink = null;

      if (current >= totalBytes) {
        if (await destinationFile.exists()) {
          await destinationFile.delete();
        }
        await tempFile.rename(destinationFile.path);
        onProgress?.call(1.0);
        return true;
      } else {
        if (await tempFile.exists()) await tempFile.delete();
        return false;
      }
    } catch (e) {
      debugPrint('Erro ao baixar áudio local para $videoId: $e');
      try {
        await sink?.close();
      } catch (_) {}
      try {
        if (await tempFile.exists()) await tempFile.delete();
      } catch (_) {}
      return false;
    }
  }

  /// Obtém coletâneas populares / sugestões iniciais
  Future<List<Track>> getTrendingMusic() async {
    return search('melhores musicas coletanea 2026');
  }

  /// Normaliza título para evitar repetir a mesma música em uploads diferentes
  static String _normalizeTitleKey(String title) {
    return title
        .toLowerCase()
        .replaceAll(RegExp(r'\(.*?\)|\[.*?\]'), '')
        .replaceAll(RegExp(r'clipe oficial|video oficial|vídeo oficial|lyric video|áudio oficial|audio oficial|hd|4k'), '')
        .replaceAll(RegExp(r'[^a-z0-9à-ú]'), '')
        .trim();
  }

  /// Limpa sufixos de canal como "- Topic" ou "VEVO" para buscar pelo cantor/artista real
  static String _cleanArtistName(String artist, String title) {
    var cleaned = artist
        .replaceAll(RegExp(r'\s*-\s*Topic$', caseSensitive: false), '')
        .replaceAll(RegExp(r'VEVO$', caseSensitive: false), '')
        .replaceAll(RegExp(r'Oficial$', caseSensitive: false), '')
        .trim();

    // Se o título estiver no formato "Cantor - Nome da Música", extrai o cantor do título
    if (title.contains(' - ')) {
      final parts = title.split(' - ');
      if (parts.first.trim().length >= 3) {
        cleaned = parts.first.trim();
      }
    }
    return cleaned;
  }

  /// Busca músicas relacionadas ao cantor, gênero ou à música atual (para Autoplay em Busca e Descobrir)
  Future<List<Track>> getRelatedTracks(
    Track seedTrack, {
    Set<String>? excludeIds,
  }) async {
    final excluded = <String>{seedTrack.id, ...?excludeIds};
    final seenTitleKeys = <String>{_normalizeTitleKey(seedTrack.title)};
    final related = <Track>[];

    void addIfValid(Track candidate) {
      if (excluded.contains(candidate.id)) return;
      if (candidate.duration.inSeconds > 0 && candidate.duration.inSeconds < 45) {
        return; // Ignora shorts/vinhetas muito curtas
      }
      final titleKey = _normalizeTitleKey(candidate.title);
      if (titleKey.isNotEmpty && seenTitleKeys.contains(titleKey)) return;

      excluded.add(candidate.id);
      if (titleKey.isNotEmpty) seenTitleKeys.add(titleKey);
      related.add(candidate);
    }

    // 1. Tenta obter recomendações diretas do algoritmo "Watch Next / Mix" do YouTube
    try {
      final url = Uri.parse('https://www.youtube.com/youtubei/v1/next?prettyPrint=false');
      final body = json.encode({
        'context': {
          'client': {
            'clientName': 'WEB',
            'clientVersion': '2.20240101.00.00',
            'hl': 'pt',
            'gl': 'BR',
          }
        },
        'videoId': seedTrack.id,
      });

      final response = await http
          .post(
            url,
            headers: {
              'Content-Type': 'application/json',
              'User-Agent':
                  'Mozilla/5.0 (X11; Linux x86_64; rv:128.0) Gecko/20100101 Firefox/128.0',
            },
            body: body,
          )
          .timeout(const Duration(seconds: 8));

      if (response.statusCode == 200) {
        final data = json.decode(response.body) as Map<String, dynamic>;
        final results = data['contents']?['twoColumnWatchNextResults']
            ?['secondaryResults']?['secondaryResults']?['results'];
        if (results is List) {
          for (final item in results) {
            final cvr = item['compactVideoRenderer'];
            if (cvr != null) {
              final videoId = cvr['videoId'] as String?;
              if (videoId == null || videoId.isEmpty) continue;
              final title = (cvr['title']?['simpleText'] ??
                      cvr['title']?['runs']?[0]?['text'] ??
                      '') as String;
              final author = (cvr['longBylineText']?['runs']?[0]?['text'] ??
                      cvr['shortBylineText']?['runs']?[0]?['text'] ??
                      '') as String;
              final durationStr = (cvr['lengthText']?['simpleText'] ??
                      cvr['lengthText']?['runs']?[0]?['text'] ??
                      '') as String;
              if (title.isEmpty || durationStr.isEmpty) continue;

              addIfValid(
                Track(
                  id: videoId,
                  title: title,
                  artist: author.isNotEmpty ? author : seedTrack.artist,
                  thumbnailUrl: 'https://i.ytimg.com/vi/$videoId/hqdefault.jpg',
                  duration: _parseDurationString(durationStr),
                ),
              );
            }
          }
        }
      }
    } catch (e) {
      debugPrint('Aviso ao buscar WatchNext relacionados: $e');
    }

    // 2. Complementa buscando músicas do mesmo cantor/artista e estilo musical
    if (related.length < 8) {
      try {
        final cleanArtist = _cleanArtistName(seedTrack.artist, seedTrack.title);
        final query = cleanArtist.isNotEmpty
            ? '$cleanArtist melhores músicas'
            : '${seedTrack.title} músicas parecidas';
        final artistTracks = await search(query);
        for (final t in artistTracks) {
          addIfValid(t);
          if (related.length >= 15) break;
        }
      } catch (e) {
        debugPrint('Aviso ao buscar músicas do mesmo artista: $e');
      }
    }

    return related;
  }

  void dispose() {
    _yt.close();
  }

  static const List<MusicGenre> genres = [
    MusicGenre(
      id: 'all',
      label: 'Todos',
      query: 'top musicas mais tocadas brasil 2026',
      topQuery: 'top 50 brasil musicas mais tocadas 2026',
      suggestedArtists: ['Henrique & Juliano', 'Gusttavo Lima', 'Ana Castela', 'Jorge & Mateus', 'MC Ryan SP', 'Luan Santana'],
    ),
    MusicGenre(
      id: 'sertanejo',
      label: 'Sertanejo',
      query: 'sertanejo universitario 2026 lancamentos',
      topQuery: 'sertanejo mais tocadas brasil 2026',
      suggestedArtists: ['Henrique & Juliano', 'Gusttavo Lima', 'Jorge & Mateus', 'Ana Castela', 'Zé Neto & Cristiano', 'Matheus & Kauan'],
    ),
    MusicGenre(
      id: 'modao',
      label: 'Modão',
      query: 'modao sertanejo raiz antigas',
      topQuery: 'melhores modao sertanejo mais tocadas',
      suggestedArtists: ['Chitãozinho & Xororó', 'Bruno & Marrone', 'Zezé Di Camargo & Luciano', 'Milionário & José Rico', 'Eduardo Costa'],
    ),
    MusicGenre(
      id: 'funk',
      label: 'Funk',
      query: 'funk brasil 2026 lancamentos',
      topQuery: 'funk mais tocadas brasil 2026',
      suggestedArtists: ['MC Ryan SP', 'MC IG', 'MC Hariel', 'MC PH', 'Anitta', 'MC Paiva'],
    ),
    MusicGenre(
      id: 'pagode',
      label: 'Pagode',
      query: 'pagode 2026 lancamentos',
      topQuery: 'pagode mais tocadas brasil 2026',
      suggestedArtists: ['Menos é Mais', 'Ferrugem', 'Thiaguinho', 'Sorriso Maroto', 'Dilsinho', 'Turma do Pagode'],
    ),
    MusicGenre(
      id: 'forro',
      label: 'Forró / Piseiro',
      query: 'forro piseiro 2026 lancamentos',
      topQuery: 'forro piseiro mais tocadas 2026',
      suggestedArtists: ['João Gomes', 'Wesley Safadão', 'Nattan', 'Xand Avião', 'Zé Vaqueiro', 'Mari Fernandez'],
    ),
    MusicGenre(
      id: 'trap_rap',
      label: 'Trap & Rap',
      query: 'trap rap nacional 2026',
      topQuery: 'trap nacional mais tocadas 2026',
      suggestedArtists: ['Matuê', 'Filipe Ret', 'Veigh', 'Orochi', 'L7NNON', 'Hungria Hip Hop'],
    ),
    MusicGenre(
      id: 'pop',
      label: 'Pop',
      query: 'pop internacional nacional hits 2026',
      topQuery: 'top pop musicas mais tocadas 2026',
      suggestedArtists: ['The Weeknd', 'Bruno Mars', 'Dua Lipa', 'Taylor Swift', 'Billie Eilish', 'Jão'],
    ),
    MusicGenre(
      id: 'rock',
      label: 'Rock',
      query: 'rock classicos e nacional melhores musicas',
      topQuery: 'rock mais tocadas de todos os tempos',
      suggestedArtists: ['Legião Urbana', 'Charlie Brown Jr.', 'Linkin Park', 'Queen', 'Nirvana', 'Coldplay'],
    ),
    MusicGenre(
      id: 'eletronica',
      label: 'Eletrônica',
      query: 'eletronica alok vintage culture hits 2026',
      topQuery: 'eletronica mais tocadas 2026',
      suggestedArtists: ['Alok', 'Vintage Culture', 'David Guetta', 'Calvin Harris', 'Martin Garrix', 'Tiësto'],
    ),
    MusicGenre(
      id: 'gospel',
      label: 'Gospel',
      query: 'gospel louvor adoracao 2026',
      topQuery: 'musicas gospel mais tocadas 2026',
      suggestedArtists: ['Aline Barros', 'Gabriela Rocha', 'Fernandinho', 'Isadora Pompeo', 'Morada', 'Anderson Freire'],
    ),
    MusicGenre(
      id: 'mpb',
      label: 'MPB',
      query: 'mpb melhores musicas brasileiras',
      topQuery: 'mpb classicos mais tocadas',
      suggestedArtists: ['Djavan', 'Seu Jorge', 'Nando Reis', 'Anavitória', 'Marisa Monte', 'Caetano Veloso'],
    ),
  ];

  Future<List<Track>> getTracksByGenre(MusicGenre genre) async {
    return search(genre.query);
  }

  Future<List<Track>> getMostPlayedTracks(MusicGenre genre) async {
    return search(genre.topQuery);
  }

  /// Extrai indicadores de artistas (com avatar/thumb) combinando os resultados reais e os artistas do gênero
  static List<FeaturedArtist> extractFeaturedArtists({
    required MusicGenre genre,
    required List<Track> tracks,
  }) {
    final result = <FeaturedArtist>[];
    final seenNames = <String>{};

    // 1. Extrai artistas reais das músicas carregadas
    for (final t in tracks) {
      final cleaned = _cleanArtistName(t.artist, t.title);
      if (cleaned.length < 2 || cleaned.length > 36) continue;
      final lower = cleaned.toLowerCase();
      if (lower.contains('playlist') ||
          lower.contains('mix') ||
          lower.contains('top ') ||
          lower.contains('hits') ||
          lower.contains('melhores') ||
          lower.contains('coletanea') ||
          lower.contains('coletânea') ||
          lower.contains('musicas') ||
          lower.contains('músicas') ||
          lower.contains('2024') ||
          lower.contains('2025') ||
          lower.contains('2026')) {
        continue;
      }
      if (seenNames.add(lower)) {
        result.add(
          FeaturedArtist(
            name: cleaned,
            imageUrl: t.thumbnailUrl,
            genreLabel: genre.id == 'all' ? 'Em destaque' : genre.label,
          ),
        );
      }
      if (result.length >= 10) break;
    }

    // 2. Complementa com artistas curados do gênero (caso poucos artistas únicos tenham sido extraídos)
    for (final name in genre.suggestedArtists) {
      final lower = name.toLowerCase();
      if (seenNames.add(lower)) {
        // Procura se alguma track carregada menciona esse artista para reaproveitar a capa
        String? matchedThumb;
        for (final t in tracks) {
          if (t.title.toLowerCase().contains(lower) ||
              t.artist.toLowerCase().contains(lower)) {
            matchedThumb = t.thumbnailUrl;
            break;
          }
        }
        result.add(
          FeaturedArtist(
            name: name,
            imageUrl: matchedThumb,
            genreLabel: genre.id == 'all' ? 'Artista em alta' : genre.label,
          ),
        );
      }
      if (result.length >= 12) break;
    }

    return result;
  }
}

class MusicGenre {
  final String id;
  final String label;
  final String query;
  final String topQuery;
  final List<String> suggestedArtists;

  const MusicGenre({
    required this.id,
    required this.label,
    required this.query,
    required this.topQuery,
    required this.suggestedArtists,
  });
}

class FeaturedArtist {
  final String name;
  final String? imageUrl;
  final String genreLabel;

  const FeaturedArtist({
    required this.name,
    this.imageUrl,
    required this.genreLabel,
  });
}
