import 'dart:async';
import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:cached_network_image/cached_network_image.dart';
import 'package:url_launcher/url_launcher.dart';
import '../models/track.dart';
import '../models/playlist.dart';
import '../services/audio_player_service.dart';
import '../services/download_service.dart';
import '../services/playlist_service.dart';
import '../services/update_service.dart';
import '../services/youtube_service.dart';
import '../providers/auth_provider.dart';
import '../providers/theme_provider.dart';
import '../widgets/bottom_player_bar.dart';
import '../widgets/add_to_playlist_dialog.dart';
import '../widgets/auth_dialog.dart';
import '../widgets/import_by_url_dialog.dart';
import '../widgets/update_dialog.dart';

class MainScreen extends StatefulWidget {
  const MainScreen({super.key});

  @override
  State<MainScreen> createState() => _MainScreenState();
}

class _MainScreenState extends State<MainScreen> with WidgetsBindingObserver {
  static const _recentSearchesKey = 'daplayer_recent_searches';
  static const _deepLinkChannel = MethodChannel('com.daplayer.daplayer/deeplink');
  static const _connectivityChannel = MethodChannel('com.daplayer.daplayer/connectivity');
  final GlobalKey<ScaffoldState> _scaffoldKey = GlobalKey<ScaffoldState>();
  final TextEditingController _searchController = TextEditingController();
  final FocusNode _searchFocusNode = FocusNode();
  final YouTubeService _ytService = YouTubeService();

  int _selectedTabIndex = 0;
  MusicGenre _selectedGenre = YouTubeService.genres.first;
  List<Track> _searchResults = [];
  List<String> _searchSuggestions = [];
  List<Track> _trendingTracks = [];
  List<Track> _mostPlayedTracks = [];
  List<FeaturedArtist> _featuredArtists = [];
  final Map<String, List<Track>> _genreTracksCache = {};
  final Map<String, List<Track>> _genreTopCache = {};
  List<String> _recentSearches = [];
  bool _isSearching = false;
  bool _isLoadingSuggestions = false;
  bool _showSuggestions = false;
  bool _isLoadingTrending = true;
  bool _isOffline = false;
  bool _isUpdateDialogOpen = false;
  bool _isProbingInternet = false;
  String? _pendingSearchQuery;
  String? _lastHandledShareCode;
  String _appVersion = '1.0.4';
  Timer? _reconnectTimer;
  Timer? _suggestionDebounce;
  int _suggestionRequestId = 0;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _initConnectivityMonitor();
    _loadRecentSearches();
    _loadTrending();
    _initDeepLinks();
    _initAutoUpdateCheck();
  }

  void _initConnectivityMonitor() {
    _connectivityChannel.setMethodCallHandler((call) async {
      if (call.method == 'onNetworkAvailable') {
        await _onInternetRestored();
      } else if (call.method == 'onNetworkLost') {
        if (mounted) {
          setState(() => _isOffline = true);
        }
        _startReconnectWatcher();
      }
    });
  }

  Future<bool> _hasRealInternet() async {
    try {
      final result = await InternetAddress.lookup('www.youtube.com')
          .timeout(const Duration(seconds: 3));
      return result.isNotEmpty && result.first.rawAddress.isNotEmpty;
    } catch (_) {
      return false;
    }
  }

  void _startReconnectWatcher() {
    if (_reconnectTimer != null && _reconnectTimer!.isActive) return;
    _reconnectTimer = Timer.periodic(const Duration(seconds: 4), (_) async {
      if (!mounted) {
        _reconnectTimer?.cancel();
        return;
      }
      if (!_isOffline && _trendingTracks.isNotEmpty && _pendingSearchQuery == null) {
        _reconnectTimer?.cancel();
        return;
      }
      if (_isProbingInternet) return;
      _isProbingInternet = true;
      try {
        final online = await _hasRealInternet();
        if (online && mounted) {
          await _onInternetRestored();
        }
      } finally {
        _isProbingInternet = false;
      }
    });
  }

  Future<void> _onInternetRestored() async {
    if (!mounted) return;
    final online = await _hasRealInternet();
    if (!online || !mounted) return;

    _reconnectTimer?.cancel();
    if (_isOffline) {
      setState(() => _isOffline = false);
    }

    // Recarrega automaticamente as músicas da tela inicial se ainda não carregaram
    if (_trendingTracks.isEmpty && !_isLoadingTrending) {
      unawaited(_loadTrending());
    }

    // Se o usuário tentou buscar algo enquanto estava sem internet, executa a busca automaticamente
    final pendingQuery = _pendingSearchQuery;
    if (pendingQuery != null && pendingQuery.isNotEmpty && !_isSearching) {
      _pendingSearchQuery = null;
      unawaited(_performSearch(pendingQuery));
    }

    // Aproveita para sincronizar as coletâneas do usuário com a nuvem e baixar pendências offline
    final auth = Provider.of<AuthProvider>(context, listen: false);
    final playlistService = Provider.of<PlaylistService>(context, listen: false);
    if (auth.currentUser != null) {
      unawaited(playlistService.setActiveUser(auth.currentUser!.id));
    }
    unawaited(DownloadService.instance.syncOfflinePlaylists(playlistService.playlists));
  }

  Future<void> _initAutoUpdateCheck() async {
    final ver = await UpdateService.instance.getCurrentVersion();
    if (mounted) {
      setState(() => _appVersion = ver);
    }
    // Aguarda 3 segundos para não atrasar o carregamento inicial e verifica atualizações no GitHub Releases
    await Future.delayed(const Duration(seconds: 3));
    if (!mounted) return;
    await _checkForAppUpdate(silent: true);
  }

  Future<void> _checkForAppUpdate({bool silent = false}) async {
    if (_isUpdateDialogOpen) return;
    final info = await UpdateService.instance.checkForUpdate(forceNotify: !silent);
    if (!mounted) return;

    if (info != null) {
      if (silent) {
        final shouldShow = await UpdateService.instance.shouldAutoPrompt(info);
        if (!shouldShow || !mounted) return;
      }
      _isUpdateDialogOpen = true;
      await showDialog(
        context: context,
        builder: (ctx) => UpdateDialog(updateInfo: info),
      );
      _isUpdateDialogOpen = false;
    } else if (!silent) {
      final palette = Provider.of<ThemeProvider>(context, listen: false).current;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text('DaPlayer v$_appVersion já está na versão mais recente!'),
          backgroundColor: palette.primary,
          behavior: SnackBarBehavior.floating,
        ),
      );
    }
  }

  Future<bool> _confirmExitApp(AppThemePalette palette) async {
    final res = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: palette.cardBg,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(18)),
        title: const Text(
          'Sair do DaPlayer?',
          style: TextStyle(color: Colors.white, fontWeight: FontWeight.bold, fontSize: 18),
        ),
        content: const Text(
          'Tem certeza que deseja sair do aplicativo?',
          style: TextStyle(color: Colors.white70, fontSize: 14),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text('Cancelar', style: TextStyle(color: Colors.white60)),
          ),
          ElevatedButton(
            style: ElevatedButton.styleFrom(
              backgroundColor: palette.primary,
              shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(24)),
            ),
            onPressed: () => Navigator.of(ctx).pop(true),
            child: const Text('Sair', style: TextStyle(color: Colors.white, fontWeight: FontWeight.bold)),
          ),
        ],
      ),
    );
    return res == true;
  }

  Future<void> _confirmLogout(AuthProvider auth, AppThemePalette palette) async {
    final res = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: palette.cardBg,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(18)),
        title: const Text(
          'Sair da conta?',
          style: TextStyle(color: Colors.white, fontWeight: FontWeight.bold, fontSize: 18),
        ),
        content: const Text(
          'Tem certeza que deseja desconectar sua conta do DaPlayer?',
          style: TextStyle(color: Colors.white70, fontSize: 14),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text('Cancelar', style: TextStyle(color: Colors.white60)),
          ),
          ElevatedButton(
            style: ElevatedButton.styleFrom(
              backgroundColor: Colors.redAccent,
              shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(24)),
            ),
            onPressed: () => Navigator.of(ctx).pop(true),
            child: const Text('Sair', style: TextStyle(color: Colors.white, fontWeight: FontWeight.bold)),
          ),
        ],
      ),
    );
    if (res == true) {
      await auth.logout();
    }
  }

  String _getGreeting() {
    final hour = DateTime.now().hour;
    if (hour < 12) return 'Bom dia';
    if (hour < 18) return 'Boa tarde';
    return 'Boa noite';
  }

  Future<void> _initDeepLinks() async {
    _deepLinkChannel.setMethodCallHandler((call) async {
      if (call.method == 'onSharedText') {
        final text = call.arguments as String?;
        if (text != null && text.trim().isNotEmpty) {
          await _handleIncomingSharedText(text.trim());
        }
      }
    });

    try {
      final initialText = await _deepLinkChannel.invokeMethod<String>('getInitialSharedText');
      if (initialText != null && initialText.trim().isNotEmpty) {
        await _handleIncomingSharedText(initialText.trim());
      }
    } catch (_) {}
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      _checkClipboardForSharedPlaylist();
      if (_isOffline || _trendingTracks.isEmpty || _pendingSearchQuery != null) {
        unawaited(_onInternetRestored());
      }
    }
  }

  Future<void> _checkClipboardForSharedPlaylist() async {
    try {
      final data = await Clipboard.getData('text/plain');
      final text = data?.text?.trim();
      if (text == null || text.isEmpty) return;
      if (!PlaylistService.isShareCode(text)) return;

      final match = RegExp(r'(?:daplayer://playlist/|[?&]daplayer=)([A-Za-z0-9_\-=]+)')
          .firstMatch(text);
      if (match == null) return;
      final token = match.group(1)!;
      if (_lastHandledShareCode == token) return;
      _lastHandledShareCode = token;

      final decoded = PlaylistService.decodeShareCode(text);
      if (decoded == null || decoded.tracks.isEmpty || !mounted) return;

      final playlistService = Provider.of<PlaylistService>(context, listen: false);
      // Se já tiver uma coletânea com exatamente o mesmo nome e quantidade, ignora
      if (playlistService.playlists.any(
        (p) => p.name == decoded.name && p.tracks.length == decoded.tracks.length,
      )) {
        return;
      }

      final palette = Provider.of<ThemeProvider>(context, listen: false).current;
      showDialog(
        context: context,
        builder: (ctx) => AlertDialog(
          backgroundColor: palette.cardBg,
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
          title: Row(
            children: [
              Icon(Icons.library_music, color: palette.accent),
              const SizedBox(width: 10),
              const Expanded(
                child: Text(
                  'Coletânea Compartilhada Detectada',
                  style: TextStyle(color: Colors.white, fontSize: 16, fontWeight: FontWeight.bold),
                ),
              ),
            ],
          ),
          content: Text(
            'Deseja importar a coletânea "${decoded.name}" (${decoded.tracks.length} músicas) que está na sua área de transferência?',
            style: const TextStyle(color: Colors.white70, fontSize: 13),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(ctx).pop(),
              child: const Text('Agora não', style: TextStyle(color: Colors.white54)),
            ),
            ElevatedButton.icon(
              style: ElevatedButton.styleFrom(backgroundColor: palette.primary),
              onPressed: () async {
                Navigator.of(ctx).pop();
                await playlistService.addPlaylist(decoded);
                if (mounted) {
                  setState(() => _selectedTabIndex = 2);
                  ScaffoldMessenger.of(context).showSnackBar(
                    SnackBar(
                      content: Text(
                        'Coletânea "${decoded.name}" importada com ${decoded.tracks.length} músicas!',
                      ),
                      backgroundColor: palette.primary,
                    ),
                  );
                }
              },
              icon: const Icon(Icons.download_done, color: Colors.white, size: 18),
              label: const Text('Importar Coletânea', style: TextStyle(color: Colors.white)),
            ),
          ],
        ),
      );
    } catch (_) {}
  }

  Future<void> _handleIncomingSharedText(String text) async {
    if (!mounted) return;
    final decoded = PlaylistService.decodeShareCode(text);
    if (decoded != null && decoded.tracks.isNotEmpty) {
      final playlistService = Provider.of<PlaylistService>(context, listen: false);
      final playerService = Provider.of<AudioPlayerService>(context, listen: false);
      await playlistService.addPlaylist(decoded);
      if (mounted) {
        setState(() => _selectedTabIndex = 2);
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              'Coletânea "${decoded.name}" (${decoded.tracks.length} músicas) importada e iniciando reprodução!',
            ),
          ),
        );
      }
      await playerService.playPlaylist(decoded);
      return;
    }

    if (YouTubeService.isYouTubeUrl(text)) {
      _showImportByUrlDialog(context, initialUrl: text);
    }
  }

  Future<void> _loadRecentSearches() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final saved = prefs.getStringList(_recentSearchesKey);
      if (saved != null && mounted) {
        setState(() {
          _recentSearches = saved;
        });
      }
    } catch (e) {
      debugPrint('Erro ao carregar histórico de buscas: $e');
    }
  }

  Future<void> _saveRecentSearch(String query) async {
    final trimmed = query.trim();
    if (trimmed.isEmpty ||
        YouTubeService.isYouTubeUrl(trimmed) ||
        PlaylistService.isShareCode(trimmed)) {
      return;
    }

    final updated = List<String>.from(_recentSearches)
      ..removeWhere((item) => item.toLowerCase() == trimmed.toLowerCase())
      ..insert(0, trimmed);

    if (updated.length > 15) {
      updated.removeRange(15, updated.length);
    }

    setState(() {
      _recentSearches = updated;
    });

    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setStringList(_recentSearchesKey, updated);
    } catch (e) {
      debugPrint('Erro ao salvar histórico de buscas: $e');
    }
  }

  Future<void> _removeRecentSearch(String query) async {
    final updated = List<String>.from(_recentSearches)..remove(query);
    setState(() {
      _recentSearches = updated;
    });
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setStringList(_recentSearchesKey, updated);
    } catch (_) {}
  }

  Future<void> _clearRecentSearches() async {
    setState(() {
      _recentSearches = [];
    });
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.remove(_recentSearchesKey);
    } catch (_) {}
  }

  Future<void> _selectGenre(MusicGenre genre) async {
    if (_selectedGenre.id == genre.id && _trendingTracks.isNotEmpty) return;
    setState(() {
      _selectedGenre = genre;
    });
    await _loadTrending();
  }

  Future<void> _loadTrending({bool forceRefresh = false}) async {
    final genre = _selectedGenre;

    if (!forceRefresh && _genreTracksCache.containsKey(genre.id)) {
      final cachedTracks = _genreTracksCache[genre.id]!;
      final cachedTop = _genreTopCache[genre.id] ?? [];
      if (mounted) {
        setState(() {
          _trendingTracks = cachedTracks;
          _mostPlayedTracks = cachedTop;
          _featuredArtists = YouTubeService.extractFeaturedArtists(
            genre: genre,
            tracks: [...cachedTop, ...cachedTracks],
          );
          _isLoadingTrending = false;
          _isOffline = false;
        });
      }
      return;
    }

    if (mounted) {
      setState(() => _isLoadingTrending = true);
    }

    final fetched = await Future.wait([
      _ytService.getTracksByGenre(genre),
      _ytService.getMostPlayedTracks(genre),
    ]);
    if (!mounted) return;
    // Se o usuário trocou de gênero enquanto carregava, descarta o resultado antigo
    if (_selectedGenre.id != genre.id) return;

    final results = fetched[0];
    final topResults = fetched[1];

    if (results.isEmpty && topResults.isEmpty) {
      final online = await _hasRealInternet();
      if (!mounted) return;
      setState(() {
        _trendingTracks = [];
        _mostPlayedTracks = [];
        _featuredArtists = [];
        _isLoadingTrending = false;
        _isOffline = !online;
      });
      if (!online) {
        _startReconnectWatcher();
      }
    } else {
      _reconnectTimer?.cancel();
      final effectiveMain = results.isNotEmpty ? results : topResults;
      final effectiveTop = topResults.isNotEmpty ? topResults : results;
      _genreTracksCache[genre.id] = effectiveMain;
      _genreTopCache[genre.id] = effectiveTop;
      setState(() {
        _trendingTracks = effectiveMain;
        _mostPlayedTracks = effectiveTop;
        _featuredArtists = YouTubeService.extractFeaturedArtists(
          genre: genre,
          tracks: [...effectiveTop, ...effectiveMain],
        );
        _isLoadingTrending = false;
        _isOffline = false;
      });
    }
  }

  List<String> _getLocalSuggestions(String query) {
    final lowerQuery = query.toLowerCase();
    final seen = <String>{};
    final matches = <String>[];

    for (final term in _recentSearches) {
      if (term.toLowerCase().contains(lowerQuery) &&
          seen.add(term.toLowerCase())) {
        matches.add(term);
        if (matches.length >= 4) break;
      }
    }

    for (final genre in YouTubeService.genres) {
      for (final artist in genre.suggestedArtists) {
        if (artist.toLowerCase().contains(lowerQuery) &&
            seen.add(artist.toLowerCase())) {
          matches.add(artist);
          if (matches.length >= 6) return matches;
        }
      }
    }

    return matches;
  }

  void _onSearchTextChanged(String value) {
    _suggestionDebounce?.cancel();
    final trimmed = value.trim();

    if (trimmed.isEmpty ||
        YouTubeService.isYouTubeUrl(trimmed) ||
        PlaylistService.isShareCode(trimmed)) {
      _suggestionRequestId++;
      setState(() {
        _searchSuggestions = [];
        _isLoadingSuggestions = false;
        _showSuggestions = false;
      });
      return;
    }

    final localMatches = _getLocalSuggestions(trimmed);
    setState(() {
      _selectedTabIndex = 1;
      _showSuggestions = true;
      _isLoadingSuggestions = true;
      _searchSuggestions = localMatches;
    });

    final requestId = ++_suggestionRequestId;
    _suggestionDebounce = Timer(const Duration(milliseconds: 220), () async {
      final remoteSuggestions = await _ytService.getSearchSuggestions(trimmed);
      if (!mounted ||
          requestId != _suggestionRequestId ||
          _searchController.text.trim() != trimmed) {
        return;
      }

      final seen = <String>{};
      final merged = <String>[];

      // Prioriza histórico recente compatível com o texto digitado
      final lowerQuery = trimmed.toLowerCase();
      for (final term in _recentSearches) {
        if (term.toLowerCase().contains(lowerQuery) &&
            seen.add(term.toLowerCase())) {
          merged.add(term);
          if (merged.length >= 3) break;
        }
      }

      // Completa com sugestões em tempo real do YouTube
      for (final suggestion in remoteSuggestions) {
        if (seen.add(suggestion.toLowerCase())) {
          merged.add(suggestion);
          if (merged.length >= 10) break;
        }
      }

      // Fallback offline: mantém correspondências locais (histórico + artistas sugeridos)
      if (merged.isEmpty && localMatches.isNotEmpty) {
        merged.addAll(localMatches);
      }

      setState(() {
        _searchSuggestions = merged;
        _isLoadingSuggestions = false;
      });
    });
  }

  void _clearSearchField({bool keepSearchTab = false}) {
    _suggestionDebounce?.cancel();
    _suggestionRequestId++;
    _searchController.clear();
    setState(() {
      _searchResults = [];
      _searchSuggestions = [];
      _isLoadingSuggestions = false;
      _showSuggestions = false;
      if (keepSearchTab) {
        _selectedTabIndex = 1;
      }
    });
  }

  Future<void> _performSearch(String query) async {
    final trimmed = query.trim();
    if (trimmed.isEmpty) return;

    _suggestionDebounce?.cancel();
    _suggestionRequestId++;
    _searchFocusNode.unfocus();
    if (_showSuggestions || _isLoadingSuggestions) {
      setState(() {
        _showSuggestions = false;
        _isLoadingSuggestions = false;
      });
    }

    // Detecta código de coletânea compartilhada do DaPlayer
    if (PlaylistService.isShareCode(trimmed)) {
      _showImportByUrlDialog(context, initialUrl: trimmed);
      return;
    }

    // Detecta se o usuário colou diretamente um link do YouTube (Vídeo ou Playlist)
    if (YouTubeService.isYouTubeUrl(trimmed)) {
      final playlistId = YouTubeService.extractPlaylistId(trimmed);
      if (playlistId != null) {
        _showImportByUrlDialog(context, initialUrl: trimmed);
        return;
      }

      final videoId = YouTubeService.extractVideoId(trimmed);
      if (videoId != null) {
        setState(() {
          _isSearching = true;
          _selectedTabIndex = 1;
        });

        final track = await _ytService.getTrackFromUrl(trimmed);
        if (mounted) {
          setState(() {
            _searchResults = track != null ? [track] : [];
            _isSearching = false;
          });
        }
        return;
      }
    }

    _searchController.text = trimmed;
    await _saveRecentSearch(trimmed);

    setState(() {
      _isSearching = true;
      _selectedTabIndex = 1; // Alterna para a aba de resultados
    });

    final results = await _ytService.search(trimmed);
    if (!mounted) return;

    if (results.isEmpty) {
      final online = await _hasRealInternet();
      if (!mounted) return;
      setState(() {
        _searchResults = [];
        _isSearching = false;
        _isOffline = !online;
        if (!online) {
          _pendingSearchQuery = trimmed;
        }
      });
      if (!online) {
        _startReconnectWatcher();
      }
    } else {
      _pendingSearchQuery = null;
      setState(() {
        _searchResults = results;
        _isSearching = false;
        _isOffline = false;
      });
    }
  }

  void _showImportByUrlDialog(BuildContext context, {String? initialPlaylistId, String? initialUrl}) {
    showDialog(
      context: context,
      builder: (ctx) => ImportByUrlDialog(
        initialPlaylistId: initialPlaylistId,
        initialUrl: initialUrl,
      ),
    );
  }

  @override
  void dispose() {
    _reconnectTimer?.cancel();
    _suggestionDebounce?.cancel();
    WidgetsBinding.instance.removeObserver(this);
    _searchFocusNode.dispose();
    _searchController.dispose();
    _ytService.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final playerService = Provider.of<AudioPlayerService>(context, listen: false);
    // Observa apenas mudanças na faixa atual, play/pause ou estado de pré-carregamento/buffer
    context.select<AudioPlayerService, (String?, bool, bool)>(
      (s) => (s.currentTrack?.id, s.isPlaying, s.isBuffering),
    );
    final auth = Provider.of<AuthProvider>(context);
    final palette = Provider.of<ThemeProvider>(context).current;
    final isMobile = MediaQuery.of(context).size.width < 720;

    final mainContent = Column(
      children: [
        _buildTopHeader(auth, palette, isMobile: isMobile),
        Expanded(
          child: IndexedStack(
            index: _selectedTabIndex,
            children: [
              _buildTrendingView(playerService, palette, isMobile: isMobile),
              _buildSearchResultsView(playerService, palette, isMobile: isMobile),
              _buildMyPlaylistsView(playerService, palette, isMobile: isMobile),
            ],
          ),
        ),
        const BottomPlayerBar(),
      ],
    );

    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (didPop, _) async {
        if (didPop) return;
        if (_scaffoldKey.currentState?.isDrawerOpen == true) {
          _scaffoldKey.currentState?.closeDrawer();
          return;
        }
        if (_selectedTabIndex != 0) {
          setState(() => _selectedTabIndex = 0);
          return;
        }
        if (Platform.isAndroid) {
          final shouldExit = await _confirmExitApp(palette);
          if (shouldExit) {
            SystemNavigator.pop();
          }
        }
      },
      child: Scaffold(
        key: _scaffoldKey,
        backgroundColor: palette.scaffoldBg,
        drawer: isMobile
            ? Drawer(
                backgroundColor: const Color(0xFF121216),
                child: SafeArea(
                  child: _buildSidebar(auth, palette, isDrawer: true),
                ),
              )
            : null,
        bottomNavigationBar: isMobile ? _buildMobileNavBar(palette) : null,
        body: isMobile
            ? SafeArea(child: mainContent)
            : Row(
                children: [
                  _buildSidebar(auth, palette),
                  Expanded(child: mainContent),
                ],
              ),
      ),
    );
  }

  Widget _buildMobileNavBar(AppThemePalette palette) {
    return Container(
      decoration: BoxDecoration(
        color: const Color(0xFF0E0E12),
        border: Border(
          top: BorderSide(color: Colors.white.withValues(alpha: 0.06), width: 0.8),
        ),
      ),
      child: BottomNavigationBar(
        backgroundColor: Colors.transparent,
        elevation: 0,
        selectedItemColor: Colors.white,
        unselectedItemColor: Colors.white54,
        selectedFontSize: 11,
        unselectedFontSize: 11,
        type: BottomNavigationBarType.fixed,
        currentIndex: _selectedTabIndex,
        onTap: (index) => setState(() => _selectedTabIndex = index),
        items: const [
          BottomNavigationBarItem(
            icon: Icon(Icons.home_outlined, size: 24),
            activeIcon: Icon(Icons.home_rounded, size: 24),
            label: 'Início',
          ),
          BottomNavigationBarItem(
            icon: Icon(Icons.search_rounded, size: 24),
            activeIcon: Icon(Icons.search_rounded, size: 24),
            label: 'Buscar',
          ),
          BottomNavigationBarItem(
            icon: Icon(Icons.library_music_outlined, size: 24),
            activeIcon: Icon(Icons.library_music_rounded, size: 24),
            label: 'Biblioteca',
          ),
        ],
      ),
    );
  }

  Widget _buildSidebar(AuthProvider auth, AppThemePalette palette, {bool isDrawer = false}) {
    return Container(
      width: isDrawer ? null : 250,
      color: palette.sidebarBg,
      child: Column(
        children: [
          const SizedBox(height: 32),
          // Logotipo do DaPlayer
          Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Container(
                padding: const EdgeInsets.all(8),
                decoration: BoxDecoration(
                  gradient: LinearGradient(
                    colors: [palette.primary, palette.gradientEnd],
                  ),
                  borderRadius: BorderRadius.circular(12),
                ),
                child: const Icon(Icons.music_note, color: Colors.white, size: 26),
              ),
              const SizedBox(width: 12),
              Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Text(
                    'DaPlayer',
                    style: TextStyle(
                      color: Colors.white,
                      fontSize: 20,
                      fontWeight: FontWeight.bold,
                      letterSpacing: 0.5,
                    ),
                  ),
                  Text(
                    'by Jhonathan Vitor',
                    style: TextStyle(
                      color: palette.primaryLight,
                      fontSize: 10.5,
                      fontWeight: FontWeight.w600,
                      letterSpacing: 0.2,
                    ),
                  ),
                ],
              ),
            ],
          ),
          const SizedBox(height: 36),

          // Itens de Navegação estilo Spotify
          _sidebarItem(
            index: 0,
            icon: Icons.home_outlined,
            activeIcon: Icons.home_rounded,
            title: 'Início',
            palette: palette,
            isDrawer: isDrawer,
          ),
          _sidebarItem(
            index: 1,
            icon: Icons.search_rounded,
            activeIcon: Icons.search_rounded,
            title: 'Buscar',
            palette: palette,
            isDrawer: isDrawer,
          ),
          _sidebarItem(
            index: 2,
            icon: Icons.library_music_outlined,
            activeIcon: Icons.library_music_rounded,
            title: 'Sua Biblioteca',
            palette: palette,
            isDrawer: isDrawer,
          ),

          // Botão de Seletor de Temas na barra lateral / menu mobile
          ListTile(
            leading: Icon(Icons.palette_outlined, color: palette.accent),
            title: const Text(
              'Temas do App',
              style: TextStyle(color: Colors.white70),
            ),
            subtitle: Text(
              palette.name,
              style: TextStyle(color: palette.primaryLight, fontSize: 11),
            ),
            contentPadding: const EdgeInsets.symmetric(horizontal: 20),
            onTap: () {
              if (isDrawer) {
                _scaffoldKey.currentState?.closeDrawer();
              }
              _showThemePickerDialog(context);
            },
          ),

          // Botão de Verificar Atualizações (GitHub Releases)
          Consumer<UpdateService>(
            builder: (context, updateService, _) {
              final hasUpdate = updateService.hasUpdate;
              final nextVersion = updateService.availableUpdate?.latestVersion;
              return ListTile(
                leading: Stack(
                  clipBehavior: Clip.none,
                  children: [
                    Icon(
                      Icons.system_update_outlined,
                      color: hasUpdate ? palette.accent : Colors.white60,
                    ),
                    if (hasUpdate)
                      Positioned(
                        right: -2,
                        top: -2,
                        child: Container(
                          width: 9,
                          height: 9,
                          decoration: BoxDecoration(
                            color: palette.accent,
                            shape: BoxShape.circle,
                          ),
                        ),
                      ),
                  ],
                ),
                title: Text(
                  hasUpdate ? 'Atualizar App' : 'Atualizações',
                  style: TextStyle(
                    color: hasUpdate ? Colors.white : Colors.white70,
                    fontWeight: hasUpdate ? FontWeight.bold : FontWeight.normal,
                  ),
                ),
                subtitle: Text(
                  updateService.isChecking
                      ? 'Verificando...'
                      : hasUpdate
                          ? 'Nova versão v$nextVersion!'
                          : 'Versão v$_appVersion',
                  style: TextStyle(
                    color: hasUpdate ? palette.accent : Colors.white54,
                    fontSize: 11,
                  ),
                ),
                contentPadding: const EdgeInsets.symmetric(horizontal: 20),
                onTap: updateService.isChecking
                    ? null
                    : () {
                        if (isDrawer) {
                          _scaffoldKey.currentState?.closeDrawer();
                        }
                        _checkForAppUpdate(silent: false);
                      },
              );
            },
          ),

          const Spacer(),

          // Card do Usuário (SQLite Criptografado)
          _buildUserProfileCard(auth, palette),

          const SizedBox(height: 8),

          // Indicador de Status de Segundo Plano (exibido apenas em Desktop: Linux/Windows/macOS)
          if (!isDrawer && (Platform.isLinux || Platform.isWindows || Platform.isMacOS)) ...[
            Container(
              margin: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
              padding: const EdgeInsets.all(10),
              decoration: BoxDecoration(
                color: palette.cardBg,
                borderRadius: BorderRadius.circular(10),
                border: Border.all(color: Colors.white10),
              ),
              child: Row(
                children: [
                  Icon(Icons.system_update_alt, color: palette.primaryLight, size: 16),
                  const SizedBox(width: 8),
                  const Expanded(
                    child: Text(
                      'Minimiza para a bandeja do sistema',
                      style: TextStyle(color: Colors.white54, fontSize: 10),
                    ),
                  ),
                ],
              ),
            ),
          ],
          Padding(
            padding: const EdgeInsets.only(top: 6, bottom: 12),
            child: Text(
              'DaPlayer v$_appVersion • by Jhonathan Vitor',
              textAlign: TextAlign.center,
              style: TextStyle(
                color: Colors.white.withValues(alpha: 0.38),
                fontSize: 11,
                fontWeight: FontWeight.w500,
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildUserProfileCard(AuthProvider auth, AppThemePalette palette) {
    if (!auth.isAuthenticated) {
      return Container(
        margin: const EdgeInsets.symmetric(horizontal: 16),
        padding: const EdgeInsets.all(12),
        decoration: BoxDecoration(
          color: palette.cardBg,
          borderRadius: BorderRadius.circular(14),
          border: Border.all(color: palette.primary.withValues(alpha: 0.3)),
        ),
        child: ElevatedButton.icon(
          style: ElevatedButton.styleFrom(
            backgroundColor: palette.primary,
            minimumSize: const Size.fromHeight(38),
            shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
          ),
          onPressed: () => _openAuthDialog(),
          icon: const Icon(Icons.person, color: Colors.white, size: 16),
          label: const Text('Entrar / Cadastrar', style: TextStyle(color: Colors.white, fontSize: 12)),
        ),
      );
    }

    final user = auth.currentUser!;
    final initials = user.name.trim().isNotEmpty
        ? user.name.trim()[0].toUpperCase()
        : 'U';

    return Container(
      margin: const EdgeInsets.symmetric(horizontal: 16),
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: palette.cardBg,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: Colors.white10),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              CircleAvatar(
                radius: 18,
                backgroundColor: palette.primary,
                child: Text(
                  initials,
                  style: const TextStyle(color: Colors.white, fontWeight: FontWeight.bold, fontSize: 14),
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      user.name,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(color: Colors.white, fontWeight: FontWeight.bold, fontSize: 13),
                    ),
                    Text(
                      user.email,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(color: Colors.white54, fontSize: 11),
                    ),
                  ],
                ),
              ),
              IconButton(
                icon: const Icon(Icons.logout, color: Colors.white54, size: 18),
                tooltip: 'Sair da Conta',
                onPressed: () => _confirmLogout(auth, palette),
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _sidebarItem({
    required int index,
    required IconData icon,
    required IconData activeIcon,
    required String title,
    required AppThemePalette palette,
    bool isDrawer = false,
  }) {
    final isSelected = _selectedTabIndex == index;
    return ListTile(
      leading: Icon(
        isSelected ? activeIcon : icon,
        color: isSelected ? palette.primaryLight : Colors.white60,
      ),
      title: Text(
        title,
        style: TextStyle(
          color: isSelected ? Colors.white : Colors.white60,
          fontWeight: isSelected ? FontWeight.bold : FontWeight.normal,
        ),
      ),
      selected: isSelected,
      selectedTileColor: palette.activeTileBg,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
      contentPadding: const EdgeInsets.symmetric(horizontal: 20),
      onTap: () {
        setState(() => _selectedTabIndex = index);
        if (isDrawer) {
          _scaffoldKey.currentState?.closeDrawer();
        }
      },
    );
  }

  Widget _buildTopHeader(AuthProvider auth, AppThemePalette palette, {bool isMobile = false}) {
    if (isMobile) {
      final initials = (auth.currentUser?.name.trim().isNotEmpty == true)
          ? auth.currentUser!.name.trim()[0].toUpperCase()
          : 'U';

      // Header Mobile limpo estilo Spotify
      return Container(
        padding: const EdgeInsets.fromLTRB(16, 12, 12, 10),
        color: palette.scaffoldBg,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                Builder(
                  builder: (ctx) => GestureDetector(
                    onTap: () => Scaffold.of(ctx).openDrawer(),
                    child: CircleAvatar(
                      radius: 17,
                      backgroundColor: palette.primaryLight,
                      child: Text(
                        initials,
                        style: const TextStyle(
                          color: Colors.white,
                          fontWeight: FontWeight.w800,
                          fontSize: 14,
                        ),
                      ),
                    ),
                  ),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Text(
                    _selectedTabIndex == 0
                        ? _getGreeting()
                        : _selectedTabIndex == 1
                            ? 'Buscar'
                            : 'Sua Biblioteca',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      color: Colors.white,
                      fontSize: 22,
                      fontWeight: FontWeight.w800,
                      letterSpacing: -0.5,
                    ),
                  ),
                ),
                IconButton(
                  visualDensity: VisualDensity.compact,
                  icon: const Icon(Icons.link_rounded, color: Colors.white70, size: 22),
                  tooltip: 'Colar Link / Código',
                  onPressed: () => _showImportByUrlDialog(context),
                ),
                IconButton(
                  visualDensity: VisualDensity.compact,
                  icon: Icon(Icons.palette_outlined, color: palette.primaryLight, size: 21),
                  tooltip: 'Temas',
                  onPressed: () => _showThemePickerDialog(context),
                ),
              ],
            ),
            if (_selectedTabIndex == 1) ...[
              const SizedBox(height: 12),
              Container(
                height: 46,
                decoration: BoxDecoration(
                  color: Colors.white,
                  borderRadius: BorderRadius.circular(10),
                ),
                child: TextField(
                  controller: _searchController,
                  focusNode: _searchFocusNode,
                  style: const TextStyle(color: Colors.black87, fontWeight: FontWeight.w500),
                  onTap: () {
                    if (_searchController.text.trim().isNotEmpty &&
                        !_showSuggestions &&
                        !_isSearching) {
                      _onSearchTextChanged(_searchController.text);
                    }
                  },
                  onChanged: _onSearchTextChanged,
                  decoration: InputDecoration(
                    hintText: 'O que você quer ouvir?',
                    hintStyle: const TextStyle(color: Colors.black45, fontSize: 14),
                    prefixIcon: IconButton(
                      icon: const Icon(Icons.search_rounded, color: Colors.black87, size: 22),
                      onPressed: () => _performSearch(_searchController.text),
                    ),
                    suffixIcon: _searchController.text.isNotEmpty
                        ? IconButton(
                            icon: const Icon(Icons.close_rounded, color: Colors.black54, size: 20),
                            onPressed: _clearSearchField,
                          )
                        : null,
                    border: InputBorder.none,
                    contentPadding: const EdgeInsets.symmetric(vertical: 12),
                  ),
                  onSubmitted: _performSearch,
                ),
              ),
            ],
          ],
        ),
      );
    }

    // Header Desktop clean estilo Spotify Web/Desktop
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 14),
      color: palette.headerBg,
      child: Row(
        children: [
          // Campo de Busca estilo pílula
          Expanded(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 460),
              child: Container(
                height: 44,
                decoration: BoxDecoration(
                  color: palette.cardBg,
                  borderRadius: BorderRadius.circular(24),
                  border: Border.all(color: Colors.white.withValues(alpha: 0.08)),
                ),
                child: TextField(
                  controller: _searchController,
                  focusNode: _searchFocusNode,
                  style: const TextStyle(color: Colors.white, fontSize: 14),
                  onTap: () {
                    if (_searchController.text.trim().isNotEmpty &&
                        !_showSuggestions &&
                        !_isSearching) {
                      _onSearchTextChanged(_searchController.text);
                    } else if (_searchController.text.isEmpty && _recentSearches.isNotEmpty) {
                      setState(() => _selectedTabIndex = 1);
                    }
                  },
                  onChanged: _onSearchTextChanged,
                  decoration: InputDecoration(
                    hintText: 'O que você quer ouvir? (ou cole um link)',
                    hintStyle: const TextStyle(color: Colors.white38, fontSize: 13.5),
                    prefixIcon: IconButton(
                      icon: const Icon(Icons.search_rounded, color: Colors.white60, size: 20),
                      onPressed: () => _performSearch(_searchController.text),
                    ),
                    suffixIcon: _searchController.text.isNotEmpty
                        ? IconButton(
                            icon: const Icon(Icons.clear, color: Colors.white54, size: 18),
                            onPressed: () => _clearSearchField(keepSearchTab: true),
                          )
                        : null,
                    border: InputBorder.none,
                    contentPadding: const EdgeInsets.symmetric(vertical: 11),
                  ),
                  onSubmitted: _performSearch,
                ),
              ),
            ),
          ),
          const SizedBox(width: 12),
          IconButton(
            icon: Icon(Icons.palette_outlined, color: palette.primaryLight),
            tooltip: 'Trocar Tema do App',
            onPressed: () => _showThemePickerDialog(context),
          ),
          const SizedBox(width: 4),
          OutlinedButton.icon(
            style: OutlinedButton.styleFrom(
              foregroundColor: Colors.white,
              side: BorderSide(color: Colors.white.withValues(alpha: 0.2)),
              shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(24)),
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 11),
            ),
            onPressed: () => _showImportByUrlDialog(context),
            icon: Icon(Icons.link_rounded, size: 18, color: palette.accent),
            label: const Text('Colar Link', style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600)),
          ),
          const SizedBox(width: 10),
          // Pill de Perfil estilo Spotify
          InkWell(
            borderRadius: BorderRadius.circular(24),
            onTap: () => _openAuthDialog(),
            child: Container(
              padding: const EdgeInsets.fromLTRB(4, 4, 14, 4),
              decoration: BoxDecoration(
                color: palette.cardBg,
                borderRadius: BorderRadius.circular(24),
                border: Border.all(color: Colors.white.withValues(alpha: 0.08)),
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  CircleAvatar(
                    radius: 15,
                    backgroundColor: palette.primaryLight,
                    child: Text(
                      (auth.currentUser?.name.trim().isNotEmpty == true)
                          ? auth.currentUser!.name.trim()[0].toUpperCase()
                          : 'U',
                      style: const TextStyle(
                        color: Colors.white,
                        fontWeight: FontWeight.bold,
                        fontSize: 13,
                      ),
                    ),
                  ),
                  const SizedBox(width: 8),
                  Text(
                    auth.isAuthenticated ? auth.currentUser!.name : 'Entrar',
                    style: const TextStyle(
                      color: Colors.white,
                      fontSize: 13,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }

  void _openAuthDialog() {
    final auth = Provider.of<AuthProvider>(context, listen: false);
    if (auth.isAuthenticated && auth.currentUser != null) {
      _showUserAccountDialog(context);
      return;
    }
    showDialog(
      context: context,
      builder: (ctx) => const AuthDialog(),
    );
  }

  void _showUserAccountDialog(BuildContext context) {
    showDialog(
      context: context,
      builder: (ctx) {
        final auth = Provider.of<AuthProvider>(ctx);
        final palette = Provider.of<ThemeProvider>(ctx).current;
        final user = auth.currentUser;
        if (user == null) {
          Navigator.of(ctx).pop();
          return const SizedBox.shrink();
        }
        final initials = user.name.trim().isNotEmpty
            ? user.name.trim()[0].toUpperCase()
            : 'U';

        return AlertDialog(
          backgroundColor: palette.cardBg,
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(18)),
          title: Row(
            children: [
              CircleAvatar(
                radius: 22,
                backgroundColor: palette.primary,
                child: Text(
                  initials,
                  style: const TextStyle(
                    color: Colors.white,
                    fontWeight: FontWeight.bold,
                    fontSize: 18,
                  ),
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      user.name,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        color: Colors.white,
                        fontSize: 17,
                        fontWeight: FontWeight.bold,
                      ),
                    ),
                    Text(
                      user.email,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        color: Colors.white60,
                        fontSize: 12,
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
          content: SizedBox(
            width: 360,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Container(
                  padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                  decoration: BoxDecoration(
                    color: palette.tileBg,
                    borderRadius: BorderRadius.circular(10),
                    border: Border.all(color: palette.accent.withValues(alpha: 0.3)),
                  ),
                  child: Row(
                    children: [
                      Icon(Icons.verified_user, color: palette.accent, size: 18),
                      const SizedBox(width: 8),
                      const Expanded(
                        child: Text(
                          'Sessão ativa • Conta sincronizada',
                          style: TextStyle(color: Colors.white70, fontSize: 12),
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(height: 12),
                ListTile(
                  contentPadding: const EdgeInsets.symmetric(horizontal: 8),
                  leading: Icon(Icons.library_music, color: palette.primaryLight),
                  title: const Text(
                    'Minhas Coletâneas',
                    style: TextStyle(color: Colors.white, fontSize: 14),
                  ),
                  subtitle: const Text(
                    'Acessar suas playlists salvas',
                    style: TextStyle(color: Colors.white54, fontSize: 11),
                  ),
                  onTap: () {
                    Navigator.of(ctx).pop();
                    setState(() => _selectedTabIndex = 2);
                  },
                ),
                const Divider(color: Colors.white12),
                const SizedBox(height: 4),
                ElevatedButton.icon(
                  style: ElevatedButton.styleFrom(
                    backgroundColor: Colors.redAccent.withValues(alpha: 0.2),
                    foregroundColor: Colors.redAccent,
                    side: BorderSide(color: Colors.redAccent.withValues(alpha: 0.5)),
                    padding: const EdgeInsets.symmetric(vertical: 12),
                    shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
                  ),
                  onPressed: () async {
                    Navigator.of(ctx).pop();
                    await _confirmLogout(auth, palette);
                  },
                  icon: const Icon(Icons.logout, size: 18),
                  label: const Text(
                    'Sair da Conta',
                    style: TextStyle(fontWeight: FontWeight.bold),
                  ),
                ),
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(ctx).pop(),
              child: Text('Fechar', style: TextStyle(color: palette.accent)),
            ),
          ],
        );
      },
    );
  }

  void _showThemePickerDialog(BuildContext context) {
    final themeProvider = Provider.of<ThemeProvider>(context, listen: false);
    final currentId = themeProvider.current.id;

    showDialog(
      context: context,
      builder: (ctx) {
        final activePalette = Provider.of<ThemeProvider>(ctx).current;
        return AlertDialog(
          backgroundColor: activePalette.cardBg,
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(18)),
          title: Row(
            children: [
              Icon(Icons.palette, color: activePalette.primaryLight),
              const SizedBox(width: 10),
              const Text(
                'Escolher Tema do App',
                style: TextStyle(color: Colors.white, fontSize: 18, fontWeight: FontWeight.bold),
              ),
            ],
          ),
          content: SizedBox(
            width: 420,
            child: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: ThemeProvider.themes.map((t) {
                  final isSelected = t.id == activePalette.id || (t.id == currentId && t.id == activePalette.id);
                  return Container(
                    margin: const EdgeInsets.only(bottom: 10),
                    decoration: BoxDecoration(
                      color: t.tileBg,
                      borderRadius: BorderRadius.circular(14),
                      border: Border.all(
                        color: isSelected ? t.primaryLight : Colors.white12,
                        width: isSelected ? 2 : 1,
                      ),
                    ),
                    child: ListTile(
                      leading: Container(
                        width: 42,
                        height: 42,
                        decoration: BoxDecoration(
                          gradient: LinearGradient(
                            colors: [t.primary, t.gradientEnd],
                          ),
                          borderRadius: BorderRadius.circular(10),
                        ),
                        child: Icon(t.icon, color: Colors.white, size: 22),
                      ),
                      title: Text(
                        t.name,
                        style: const TextStyle(
                          color: Colors.white,
                          fontWeight: FontWeight.bold,
                          fontSize: 14,
                        ),
                      ),
                      subtitle: Text(
                        t.subtitle,
                        style: const TextStyle(color: Colors.white60, fontSize: 11),
                      ),
                      trailing: isSelected
                          ? Icon(Icons.check_circle, color: t.accent, size: 24)
                          : Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                CircleAvatar(radius: 6, backgroundColor: t.primaryLight),
                                const SizedBox(width: 4),
                                CircleAvatar(radius: 6, backgroundColor: t.accent),
                              ],
                            ),
                      onTap: () => themeProvider.setTheme(t.id),
                    ),
                  );
                }).toList(),
              ),
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(ctx).pop(),
              child: Text('Fechar', style: TextStyle(color: activePalette.accent)),
            ),
          ],
        );
      },
    );
  }

  // Visualização Início / Descobrir estilo Spotify (Gêneros + Atalhos + Artistas + Mais Tocadas + Em Alta)
  Widget _buildTrendingView(
    AudioPlayerService playerService,
    AppThemePalette palette, {
    bool isMobile = false,
  }) {
    final playlists = Provider.of<PlaylistService>(context).playlists;
    final offlineTracks = Provider.of<DownloadService>(context).downloadedTracks;
    final quickPlaylists = playlists.take(6).toList();

    return RefreshIndicator(
      color: palette.primaryLight,
      backgroundColor: palette.cardBg,
      onRefresh: () async {
        await _loadTrending(forceRefresh: true);
      },
      child: ListView(
        physics: const AlwaysScrollableScrollPhysics(),
        padding: EdgeInsets.fromLTRB(isMobile ? 16 : 24, isMobile ? 6 : 16, isMobile ? 16 : 24, 24),
        children: [
          // 1. Bloco de Filtro por Gêneros (estilo pílulas horizontais do Spotify)
          SizedBox(
            height: 38,
            child: ListView.separated(
              scrollDirection: Axis.horizontal,
              itemCount: YouTubeService.genres.length,
              separatorBuilder: (_, __) => const SizedBox(width: 8),
              itemBuilder: (ctx, idx) {
                final genre = YouTubeService.genres[idx];
                final isSelected = genre.id == _selectedGenre.id;
                return ChoiceChip(
                  label: Text(
                    genre.label,
                    style: TextStyle(
                      color: isSelected ? const Color(0xFF121212) : Colors.white,
                      fontSize: 12.5,
                      fontWeight: isSelected ? FontWeight.w800 : FontWeight.w600,
                    ),
                  ),
                  selected: isSelected,
                  showCheckmark: false,
                  selectedColor: palette.primaryLight,
                  backgroundColor: palette.cardBg,
                  side: BorderSide(
                    color: isSelected
                        ? palette.primaryLight
                        : Colors.white.withValues(alpha: 0.1),
                  ),
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(20),
                  ),
                  onSelected: (_) => _selectGenre(genre),
                );
              },
            ),
          ),
          const SizedBox(height: 16),

          // 2. Atalhos rápidos de Coletâneas em grade 2 colunas (estilo Home do Spotify)
          if (quickPlaylists.isNotEmpty && _selectedGenre.id == 'all') ...[
            GridView.builder(
              shrinkWrap: true,
              physics: const NeverScrollableScrollPhysics(),
              gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
                crossAxisCount: isMobile ? 2 : 3,
                crossAxisSpacing: 10,
                mainAxisSpacing: 10,
                childAspectRatio: isMobile ? 3.1 : 3.6,
              ),
              itemCount: quickPlaylists.length,
              itemBuilder: (ctx, idx) {
                final pl = quickPlaylists[idx];
                final thumb = pl.tracks.isNotEmpty ? pl.tracks.first.thumbnailUrl : null;
                return InkWell(
                  borderRadius: BorderRadius.circular(8),
                  onTap: () {
                    if (pl.tracks.isNotEmpty) {
                      playerService.playPlaylist(pl);
                    } else {
                      setState(() => _selectedTabIndex = 2);
                    }
                  },
                  child: Container(
                    decoration: BoxDecoration(
                      color: palette.cardBg.withValues(alpha: 0.85),
                      borderRadius: BorderRadius.circular(8),
                    ),
                    clipBehavior: Clip.antiAlias,
                    child: Row(
                      children: [
                        AspectRatio(
                          aspectRatio: 1,
                          child: thumb != null
                              ? CachedNetworkImage(
                                  imageUrl: thumb,
                                  fit: BoxFit.cover,
                                  placeholder: (_, __) => Container(
                                    color: palette.primary.withValues(alpha: 0.3),
                                    child: const Icon(Icons.queue_music, color: Colors.white54, size: 20),
                                  ),
                                )
                              : Container(
                                  decoration: BoxDecoration(
                                    gradient: LinearGradient(
                                      colors: [palette.primary, palette.gradientEnd],
                                    ),
                                  ),
                                  child: const Icon(Icons.queue_music, color: Colors.white, size: 22),
                                ),
                        ),
                        const SizedBox(width: 10),
                        Expanded(
                          child: Padding(
                            padding: const EdgeInsets.only(right: 8),
                            child: Text(
                              pl.name,
                              maxLines: 2,
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(
                                color: Colors.white,
                                fontSize: 12.5,
                                fontWeight: FontWeight.w700,
                                height: 1.2,
                              ),
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                );
              },
            ),
            const SizedBox(height: 22),
          ],

          if (_isLoadingTrending) ...[
            const SizedBox(height: 48),
            Center(
              child: CircularProgressIndicator(color: palette.primaryLight),
            ),
            const SizedBox(height: 48),
          ] else if (_trendingTracks.isEmpty) ...[
            // Banner automático quando está offline / sem sugestões carregadas
            Container(
              padding: const EdgeInsets.all(16),
              decoration: BoxDecoration(
                color: palette.cardBg,
                borderRadius: BorderRadius.circular(14),
                border: Border.all(color: Colors.white10),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Icon(
                        _isOffline ? Icons.wifi_off_rounded : Icons.cloud_sync_rounded,
                        color: palette.accent,
                        size: 22,
                      ),
                      const SizedBox(width: 10),
                      Expanded(
                        child: Text(
                          _isOffline
                              ? 'Você está sem internet'
                              : 'Nenhuma sugestão carregada ainda',
                          style: const TextStyle(
                            color: Colors.white,
                            fontSize: 15,
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 6),
                  const Text(
                    'Assim que a internet voltar, o DaPlayer busca as músicas automaticamente sem precisar fechar o app.',
                    style: TextStyle(color: Colors.white60, fontSize: 12.5, height: 1.35),
                  ),
                  const SizedBox(height: 12),
                  ElevatedButton.icon(
                    style: ElevatedButton.styleFrom(
                      backgroundColor: palette.primaryLight,
                      elevation: 0,
                      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(24)),
                      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
                    ),
                    onPressed: _isLoadingTrending ? null : () => _loadTrending(forceRefresh: true),
                    icon: const Icon(Icons.refresh_rounded, color: Colors.white, size: 18),
                    label: const Text(
                      'Tentar agora',
                      style: TextStyle(color: Colors.white, fontWeight: FontWeight.w700, fontSize: 13),
                    ),
                  ),
                ],
              ),
            ),
            if (offlineTracks.isNotEmpty) ...[
              const SizedBox(height: 22),
              Text(
                'Suas músicas baixadas (Offline)',
                style: TextStyle(
                  color: Colors.white,
                  fontSize: isMobile ? 19 : 22,
                  fontWeight: FontWeight.w800,
                  letterSpacing: -0.4,
                ),
              ),
              const SizedBox(height: 4),
              const Text(
                'Disponíveis para ouvir agora mesmo sem internet',
                style: TextStyle(color: Colors.white54, fontSize: 12.5),
              ),
              const SizedBox(height: 12),
              ...offlineTracks.map((t) => _buildTrackTile(t, playerService, offlineTracks, palette)),
            ],
          ] else ...[
            // 3. Indicadores de Artistas (Carrossel circular estilo Spotify)
            if (_featuredArtists.isNotEmpty) ...[
              Text(
                _selectedGenre.id == 'all'
                    ? 'Artistas em destaque'
                    : 'Artistas de ${_selectedGenre.label}',
                style: TextStyle(
                  color: Colors.white,
                  fontSize: isMobile ? 19 : 22,
                  fontWeight: FontWeight.w800,
                  letterSpacing: -0.4,
                ),
              ),
              const SizedBox(height: 12),
              SizedBox(
                height: 132,
                child: ListView.separated(
                  scrollDirection: Axis.horizontal,
                  itemCount: _featuredArtists.length,
                  separatorBuilder: (_, __) => const SizedBox(width: 14),
                  itemBuilder: (ctx, idx) {
                    final artist = _featuredArtists[idx];
                    final initial = artist.name.isNotEmpty
                        ? artist.name[0].toUpperCase()
                        : 'A';
                    return InkWell(
                      borderRadius: BorderRadius.circular(12),
                      onTap: () => _performSearch(artist.name),
                      child: SizedBox(
                        width: 92,
                        child: Column(
                          children: [
                            Container(
                              width: 82,
                              height: 82,
                              decoration: BoxDecoration(
                                shape: BoxShape.circle,
                                gradient: LinearGradient(
                                  begin: Alignment.topLeft,
                                  end: Alignment.bottomRight,
                                  colors: [palette.primary, palette.gradientEnd],
                                ),
                                border: Border.all(
                                  color: Colors.white.withValues(alpha: 0.12),
                                  width: 1.5,
                                ),
                              ),
                              clipBehavior: Clip.antiAlias,
                              child: artist.imageUrl != null
                                  ? CachedNetworkImage(
                                      imageUrl: artist.imageUrl!,
                                      fit: BoxFit.cover,
                                      placeholder: (_, __) => Center(
                                        child: Text(
                                          initial,
                                          style: const TextStyle(
                                            color: Colors.white,
                                            fontSize: 28,
                                            fontWeight: FontWeight.bold,
                                          ),
                                        ),
                                      ),
                                      errorWidget: (_, __, ___) => Center(
                                        child: Text(
                                          initial,
                                          style: const TextStyle(
                                            color: Colors.white,
                                            fontSize: 28,
                                            fontWeight: FontWeight.bold,
                                          ),
                                        ),
                                      ),
                                    )
                                  : Center(
                                      child: Text(
                                        initial,
                                        style: const TextStyle(
                                          color: Colors.white,
                                          fontSize: 28,
                                          fontWeight: FontWeight.bold,
                                        ),
                                      ),
                                    ),
                            ),
                            const SizedBox(height: 8),
                            Text(
                              artist.name,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              textAlign: TextAlign.center,
                              style: const TextStyle(
                                color: Colors.white,
                                fontSize: 12,
                                fontWeight: FontWeight.w700,
                              ),
                            ),
                            Text(
                              artist.genreLabel,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              textAlign: TextAlign.center,
                              style: const TextStyle(
                                color: Colors.white54,
                                fontSize: 10.5,
                              ),
                            ),
                          ],
                        ),
                      ),
                    );
                  },
                ),
              ),
              const SizedBox(height: 22),
            ],

            // 4. Seção "Mais Tocadas" (Carrossel de Cards Numerados estilo Spotify Top Charts)
            if (_mostPlayedTracks.isNotEmpty) ...[
              Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  Expanded(
                    child: Text(
                      _selectedGenre.id == 'all'
                          ? 'Mais tocadas'
                          : 'Mais tocadas • ${_selectedGenre.label}',
                      style: TextStyle(
                        color: Colors.white,
                        fontSize: isMobile ? 19 : 22,
                        fontWeight: FontWeight.w800,
                        letterSpacing: -0.4,
                      ),
                    ),
                  ),
                  TextButton(
                    onPressed: () => playerService.playQueue(
                      _mostPlayedTracks,
                      startIndex: 0,
                    ),
                    child: Text(
                      'Tocar Top',
                      style: TextStyle(
                        color: palette.primaryLight,
                        fontWeight: FontWeight.w700,
                        fontSize: 12.5,
                      ),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 10),
              SizedBox(
                height: 196,
                child: ListView.separated(
                  scrollDirection: Axis.horizontal,
                  itemCount: _mostPlayedTracks.length > 10 ? 10 : _mostPlayedTracks.length,
                  separatorBuilder: (_, __) => const SizedBox(width: 12),
                  itemBuilder: (ctx, idx) {
                    final track = _mostPlayedTracks[idx];
                    final isCurrent = playerService.currentTrack?.id == track.id;
                    return InkWell(
                      borderRadius: BorderRadius.circular(12),
                      onTap: () => playerService.playQueue(
                        _mostPlayedTracks,
                        startIndex: idx,
                      ),
                      child: SizedBox(
                        width: 138,
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Stack(
                              children: [
                                ClipRRect(
                                  borderRadius: BorderRadius.circular(10),
                                  child: CachedNetworkImage(
                                    imageUrl: track.thumbnailUrl,
                                    width: 138,
                                    height: 138,
                                    fit: BoxFit.cover,
                                    placeholder: (_, __) => Container(
                                      width: 138,
                                      height: 138,
                                      color: Colors.white10,
                                      child: const Icon(Icons.music_note, color: Colors.white30),
                                    ),
                                  ),
                                ),
                                // Badge de Ranking (#1, #2, ...)
                                Positioned(
                                  top: 6,
                                  left: 6,
                                  child: Container(
                                    padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 3),
                                    decoration: BoxDecoration(
                                      color: Colors.black.withValues(alpha: 0.75),
                                      borderRadius: BorderRadius.circular(8),
                                    ),
                                    child: Text(
                                      '#${idx + 1}',
                                      style: TextStyle(
                                        color: idx < 3 ? palette.accent : Colors.white,
                                        fontSize: 11,
                                        fontWeight: FontWeight.w800,
                                      ),
                                    ),
                                  ),
                                ),
                                // Botão Play circular no canto da capa
                                Positioned(
                                  right: 6,
                                  bottom: 6,
                                  child: Container(
                                    width: 34,
                                    height: 34,
                                    decoration: BoxDecoration(
                                      color: palette.primaryLight,
                                      shape: BoxShape.circle,
                                      boxShadow: [
                                        BoxShadow(
                                          color: Colors.black.withValues(alpha: 0.45),
                                          blurRadius: 8,
                                        ),
                                      ],
                                    ),
                                    child: Icon(
                                      isCurrent && playerService.isPlaying
                                          ? Icons.pause_rounded
                                          : Icons.play_arrow_rounded,
                                      color: Colors.white,
                                      size: 20,
                                    ),
                                  ),
                                ),
                              ],
                            ),
                            const SizedBox(height: 8),
                            Text(
                              track.title,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                color: isCurrent ? palette.primaryLight : Colors.white,
                                fontSize: 12.5,
                                fontWeight: FontWeight.w700,
                              ),
                            ),
                            const SizedBox(height: 2),
                            Text(
                              track.artist,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(color: Colors.white54, fontSize: 11),
                            ),
                          ],
                        ),
                      ),
                    );
                  },
                ),
              ),
              const SizedBox(height: 22),
            ],

            // 5. Lista Em Alta do Gênero
            Text(
              _selectedGenre.id == 'all'
                  ? 'Em alta para você'
                  : 'Em alta em ${_selectedGenre.label}',
              style: TextStyle(
                color: Colors.white,
                fontSize: isMobile ? 19 : 22,
                fontWeight: FontWeight.w800,
                letterSpacing: -0.4,
              ),
            ),
            const SizedBox(height: 4),
            const Text(
              'Toque para ouvir e continuar com músicas relacionadas',
              style: TextStyle(color: Colors.white54, fontSize: 12.5),
            ),
            const SizedBox(height: 12),
            ..._trendingTracks.map((t) => _buildTrackTile(t, playerService, _trendingTracks, palette)),
          ],
        ],
      ),
    );
  }

  // Visualização de Resultados da Busca
  Widget _buildHighlightedSuggestionText(
    String suggestion,
    String query,
    AppThemePalette palette,
  ) {
    final trimmedQuery = query.trim();
    if (trimmedQuery.isEmpty) {
      return Text(
        suggestion,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: const TextStyle(color: Colors.white, fontSize: 14),
      );
    }

    final lowerSuggestion = suggestion.toLowerCase();
    final lowerQuery = trimmedQuery.toLowerCase();
    final matchIndex = lowerSuggestion.indexOf(lowerQuery);
    if (matchIndex < 0) {
      return Text(
        suggestion,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: const TextStyle(color: Colors.white, fontSize: 14),
      );
    }

    final before = suggestion.substring(0, matchIndex);
    final match = suggestion.substring(matchIndex, matchIndex + trimmedQuery.length);
    final after = suggestion.substring(matchIndex + trimmedQuery.length);

    return RichText(
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
      text: TextSpan(
        style: const TextStyle(color: Colors.white70, fontSize: 14),
        children: [
          if (before.isNotEmpty) TextSpan(text: before),
          TextSpan(
            text: match,
            style: TextStyle(
              color: palette.primaryLight,
              fontWeight: FontWeight.w700,
            ),
          ),
          if (after.isNotEmpty)
            TextSpan(
              text: after,
              style: const TextStyle(
                color: Colors.white,
                fontWeight: FontWeight.w500,
              ),
            ),
        ],
      ),
    );
  }

  Widget _buildSearchSuggestionsView(
    AppThemePalette palette, {
    bool isMobile = false,
  }) {
    final query = _searchController.text.trim();
    final recentSet = _recentSearches.map((e) => e.toLowerCase()).toSet();

    return ListView(
      keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
      padding: EdgeInsets.all(isMobile ? 14 : 24),
      children: [
        Row(
          mainAxisAlignment: MainAxisAlignment.spaceBetween,
          children: [
            Row(
              children: [
                Text(
                  'Sugestões',
                  style: TextStyle(
                    color: Colors.white,
                    fontSize: isMobile ? 16 : 18,
                    fontWeight: FontWeight.bold,
                  ),
                ),
                if (_isLoadingSuggestions) ...[
                  const SizedBox(width: 10),
                  SizedBox(
                    width: 14,
                    height: 14,
                    child: CircularProgressIndicator(
                      strokeWidth: 2,
                      color: palette.primaryLight,
                    ),
                  ),
                ],
              ],
            ),
            if (_searchResults.isNotEmpty)
              TextButton(
                onPressed: () {
                  _searchFocusNode.unfocus();
                  setState(() => _showSuggestions = false);
                },
                child: const Text(
                  'Ver resultados',
                  style: TextStyle(color: Colors.white60, fontSize: 12),
                ),
              ),
          ],
        ),
        const SizedBox(height: 8),
        if (_searchSuggestions.isEmpty && !_isLoadingSuggestions)
          Container(
            margin: const EdgeInsets.only(bottom: 8),
            decoration: BoxDecoration(
              color: palette.tileBg,
              borderRadius: BorderRadius.circular(12),
              border: Border.all(color: Colors.white.withValues(alpha: 0.05)),
            ),
            child: ListTile(
              dense: true,
              leading: Icon(Icons.search_rounded, color: palette.primaryLight, size: 20),
              title: Text(
                'Buscar por "$query"',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(color: Colors.white, fontSize: 14),
              ),
              onTap: () => _performSearch(query),
            ),
          )
        else
          ..._searchSuggestions.map((suggestion) {
            final isRecent = recentSet.contains(suggestion.toLowerCase());
            return Container(
              margin: const EdgeInsets.only(bottom: 8),
              decoration: BoxDecoration(
                color: palette.tileBg,
                borderRadius: BorderRadius.circular(12),
                border: Border.all(color: Colors.white.withValues(alpha: 0.05)),
              ),
              child: ListTile(
                dense: true,
                leading: Icon(
                  isRecent ? Icons.history : Icons.search_rounded,
                  color: isRecent ? palette.primaryLight : Colors.white54,
                  size: 20,
                ),
                title: _buildHighlightedSuggestionText(suggestion, query, palette),
                trailing: IconButton(
                  icon: const Icon(Icons.north_west_rounded, color: Colors.white38, size: 18),
                  tooltip: 'Preencher na busca',
                  onPressed: () {
                    _searchController.text = suggestion;
                    _searchController.selection = TextSelection.fromPosition(
                      TextPosition(offset: suggestion.length),
                    );
                    _searchFocusNode.requestFocus();
                    _onSearchTextChanged(suggestion);
                  },
                ),
                onTap: () => _performSearch(suggestion),
              ),
            );
          }),
      ],
    );
  }

  Widget _buildSearchResultsView(
    AudioPlayerService playerService,
    AppThemePalette palette, {
    bool isMobile = false,
  }) {
    if (_isSearching) {
      return Center(
        child: CircularProgressIndicator(color: palette.primaryLight),
      );
    }

    if (_showSuggestions && _searchController.text.trim().isNotEmpty) {
      return _buildSearchSuggestionsView(palette, isMobile: isMobile);
    }

    if (_searchResults.isEmpty) {
      if (_pendingSearchQuery != null && _isOffline) {
        return Center(
          child: Padding(
            padding: const EdgeInsets.all(24.0),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(Icons.wifi_off_rounded, color: palette.accent, size: 42),
                const SizedBox(height: 12),
                const Text(
                  'Sem conexão com a internet',
                  style: TextStyle(color: Colors.white, fontSize: 16, fontWeight: FontWeight.bold),
                ),
                const SizedBox(height: 6),
                Text(
                  'Assim que a internet voltar, buscaremos "$_pendingSearchQuery" automaticamente.',
                  textAlign: TextAlign.center,
                  style: const TextStyle(color: Colors.white60, fontSize: 13),
                ),
                const SizedBox(height: 16),
                ElevatedButton.icon(
                  style: ElevatedButton.styleFrom(
                    backgroundColor: palette.primaryLight,
                    shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(24)),
                  ),
                  onPressed: () => _performSearch(_pendingSearchQuery!),
                  icon: const Icon(Icons.refresh_rounded, color: Colors.white, size: 18),
                  label: const Text('Tentar novamente', style: TextStyle(color: Colors.white)),
                ),
              ],
            ),
          ),
        );
      }

      if (_recentSearches.isEmpty) {
        return const Center(
          child: Padding(
            padding: EdgeInsets.all(24.0),
            child: Text(
              'Digite um termo de pesquisa para encontrar músicas e coletâneas.',
              textAlign: TextAlign.center,
              style: TextStyle(color: Colors.white38, fontSize: 14),
            ),
          ),
        );
      }

      return ListView(
        padding: EdgeInsets.all(isMobile ? 14 : 24),
        children: [
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              Text(
                '🕒 Últimas Consultas',
                style: TextStyle(
                  color: Colors.white,
                  fontSize: isMobile ? 16 : 18,
                  fontWeight: FontWeight.bold,
                ),
              ),
              TextButton.icon(
                onPressed: _clearRecentSearches,
                icon: const Icon(Icons.delete_sweep, color: Colors.white54, size: 18),
                label: const Text(
                  'Limpar tudo',
                  style: TextStyle(color: Colors.white54, fontSize: 12),
                ),
              ),
            ],
          ),
          const SizedBox(height: 8),
          ..._recentSearches.map(
            (term) => Container(
              margin: const EdgeInsets.only(bottom: 8),
              decoration: BoxDecoration(
                color: palette.tileBg,
                borderRadius: BorderRadius.circular(12),
                border: Border.all(color: Colors.white.withValues(alpha: 0.05)),
              ),
              child: ListTile(
                dense: true,
                leading: Icon(Icons.history, color: palette.primaryLight, size: 20),
                title: Text(
                  term,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(color: Colors.white, fontSize: 14),
                ),
                trailing: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    IconButton(
                      icon: const Icon(Icons.north_west, color: Colors.white38, size: 18),
                      tooltip: 'Preencher na busca',
                      onPressed: () {
                        _searchController.text = term;
                        _searchController.selection = TextSelection.fromPosition(
                          TextPosition(offset: term.length),
                        );
                        _searchFocusNode.requestFocus();
                        _onSearchTextChanged(term);
                      },
                    ),
                    IconButton(
                      icon: const Icon(Icons.close, color: Colors.white38, size: 18),
                      tooltip: 'Remover do histórico',
                      onPressed: () => _removeRecentSearch(term),
                    ),
                  ],
                ),
                onTap: () => _performSearch(term),
              ),
            ),
          ),
        ],
      );
    }

    return ListView(
      padding: EdgeInsets.all(isMobile ? 14 : 24),
      children: [
        if (_recentSearches.isNotEmpty) ...[
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              const Text(
                '🕒 Últimas consultas',
                style: TextStyle(
                  color: Colors.white70,
                  fontSize: 12,
                  fontWeight: FontWeight.w600,
                ),
              ),
              InkWell(
                onTap: _clearRecentSearches,
                child: const Padding(
                  padding: EdgeInsets.symmetric(vertical: 4, horizontal: 4),
                  child: Text(
                    'Limpar',
                    style: TextStyle(color: Colors.white38, fontSize: 11),
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 6),
          SizedBox(
            height: 36,
            child: ListView.separated(
              scrollDirection: Axis.horizontal,
              itemCount: _recentSearches.length,
              separatorBuilder: (_, __) => const SizedBox(width: 8),
              itemBuilder: (context, index) {
                final term = _recentSearches[index];
                final isActive =
                    term.toLowerCase() == _searchController.text.trim().toLowerCase();
                return InputChip(
                  avatar: Icon(
                    Icons.history,
                    size: 15,
                    color: isActive ? Colors.white : palette.primaryLight,
                  ),
                  label: Text(
                    term,
                    style: TextStyle(
                      color: isActive ? Colors.white : Colors.white70,
                      fontSize: 12,
                    ),
                  ),
                  backgroundColor: isActive ? palette.primary : palette.cardBg,
                  side: BorderSide(
                    color: isActive ? palette.primaryLight : Colors.white12,
                  ),
                  deleteIcon: const Icon(Icons.close, size: 14, color: Colors.white54),
                  onDeleted: () => _removeRecentSearch(term),
                  onPressed: () => _performSearch(term),
                  visualDensity: VisualDensity.compact,
                );
              },
            ),
          ),
          const SizedBox(height: 16),
        ],
        Text(
          'Resultados da busca por "${_searchController.text}"',
          style: TextStyle(
            color: Colors.white,
            fontSize: isMobile ? 16 : 18,
            fontWeight: FontWeight.bold,
          ),
        ),
        const SizedBox(height: 14),
        ..._searchResults.map((t) => _buildTrackTile(t, playerService, _searchResults, palette)),
      ],
    );
  }

  // Visualização de Minhas Coletâneas
  Widget _buildMyPlaylistsView(
    AudioPlayerService playerService,
    AppThemePalette palette, {
    bool isMobile = false,
  }) {
    final playlistService = Provider.of<PlaylistService>(context);
    final playlists = playlistService.playlists;

    return ListView(
      padding: EdgeInsets.fromLTRB(isMobile ? 16 : 24, isMobile ? 8 : 20, isMobile ? 16 : 24, 24),
      children: [
        if (isMobile) ...[
          Row(
            children: [
              Expanded(
                child: ElevatedButton.icon(
                  style: ElevatedButton.styleFrom(
                    backgroundColor: palette.primaryLight,
                    elevation: 0,
                    shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(24)),
                    padding: const EdgeInsets.symmetric(vertical: 11),
                  ),
                  onPressed: () => _showCreatePlaylistDialog(playlistService, palette),
                  icon: const Icon(Icons.add_rounded, color: Colors.white, size: 18),
                  label: const Text(
                    'Nova Coletânea',
                    style: TextStyle(color: Colors.white, fontSize: 12.5, fontWeight: FontWeight.w700),
                  ),
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: OutlinedButton.icon(
                  style: OutlinedButton.styleFrom(
                    foregroundColor: Colors.white,
                    side: BorderSide(color: Colors.white.withValues(alpha: 0.22)),
                    shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(24)),
                    padding: const EdgeInsets.symmetric(vertical: 11),
                  ),
                  onPressed: () => _showImportByUrlDialog(context),
                  icon: Icon(Icons.link_rounded, size: 17, color: palette.accent),
                  label: const Text('Importar Link', style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600)),
                ),
              ),
            ],
          ),
        ] else ...[
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              const Text(
                'Sua Biblioteca',
                style: TextStyle(
                  color: Colors.white,
                  fontSize: 24,
                  fontWeight: FontWeight.w800,
                  letterSpacing: -0.5,
                ),
              ),
              Row(
                children: [
                  OutlinedButton.icon(
                    style: OutlinedButton.styleFrom(
                      foregroundColor: Colors.white,
                      side: BorderSide(color: Colors.white.withValues(alpha: 0.22)),
                      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(24)),
                    ),
                    onPressed: () => _showImportByUrlDialog(context),
                    icon: Icon(Icons.link_rounded, size: 18, color: palette.accent),
                    label: const Text('Importar por Link'),
                  ),
                  const SizedBox(width: 10),
                  ElevatedButton.icon(
                    style: ElevatedButton.styleFrom(
                      backgroundColor: palette.primaryLight,
                      elevation: 0,
                      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(24)),
                    ),
                    onPressed: () => _showCreatePlaylistDialog(playlistService, palette),
                    icon: const Icon(Icons.add_rounded, color: Colors.white),
                    label: const Text(
                      'Nova Coletânea',
                      style: TextStyle(color: Colors.white, fontWeight: FontWeight.w700),
                    ),
                  ),
                ],
              ),
            ],
          ),
        ],
        const SizedBox(height: 16),
        if (playlists.isEmpty)
          const Center(
            child: Padding(
              padding: EdgeInsets.all(40.0),
              child: Text(
                'Nenhuma coletânea criada ainda. Crie uma para organizar suas músicas!',
                style: TextStyle(color: Colors.white38),
              ),
            ),
          )
        else
          ...playlists.map(
            (pl) => _buildPlaylistCard(
              pl,
              playerService,
              playlistService,
              palette,
              isMobile: isMobile,
            ),
          ),
      ],
    );
  }

  Future<void> _handleDownloadPlaylist(
    Playlist playlist,
    DownloadService downloadService,
    PlaylistService playlistService,
    AppThemePalette palette,
  ) async {
    final isOfflineEnabled = downloadService.isPlaylistOfflineEnabled(playlist.id);
    final isAllDownloaded = downloadService.isPlaylistFullyDownloaded(playlist);

    if (isOfflineEnabled && isAllDownloaded) {
      final remove = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          backgroundColor: palette.cardBg,
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(18)),
          title: const Text(
            'Biblioteca Offline Ativa',
            style: TextStyle(color: Colors.white, fontWeight: FontWeight.bold, fontSize: 17),
          ),
          content: Text(
            'Todas as ${playlist.tracks.length} músicas de "${playlist.name}" estão baixadas offline e novas músicas adicionadas aqui são baixadas automaticamente.\n\nDeseja desativar o modo offline e remover os downloads desta biblioteca?',
            style: const TextStyle(color: Colors.white70, fontSize: 13.5),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(ctx).pop(false),
              child: const Text('Manter Offline', style: TextStyle(color: Colors.white60)),
            ),
            ElevatedButton(
              style: ElevatedButton.styleFrom(
                backgroundColor: Colors.redAccent,
                shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(24)),
              ),
              onPressed: () => Navigator.of(ctx).pop(true),
              child: const Text('Remover Downloads', style: TextStyle(color: Colors.white)),
            ),
          ],
        ),
      );
      if (remove == true) {
        await downloadService.disableOfflineForPlaylist(playlist, playlistService.playlists);
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(
              content: Text('Downloads offline removidos de "${playlist.name}".'),
              backgroundColor: palette.primary,
              behavior: SnackBarBehavior.floating,
            ),
          );
        }
      }
      return;
    }

    final messenger = ScaffoldMessenger.of(context);
    messenger.showSnackBar(
      SnackBar(
        content: Text(
          'Baixando "${playlist.name}" (${playlist.tracks.length} músicas) offline! Novas músicas adicionadas aqui também baixarão automaticamente.',
        ),
        backgroundColor: palette.primary,
        behavior: SnackBarBehavior.floating,
      ),
    );
    final count = await downloadService.enableOfflineForPlaylist(playlist);
    messenger.showSnackBar(
      SnackBar(
        content: Text(
          'Biblioteca "${playlist.name}" pronta offline ($count/${playlist.tracks.length} músicas)!',
        ),
        backgroundColor: palette.primary,
        behavior: SnackBarBehavior.floating,
      ),
    );
  }

  Widget _buildPlaylistCard(
    Playlist playlist,
    AudioPlayerService playerService,
    PlaylistService playlistService,
    AppThemePalette palette, {
    bool isMobile = false,
  }) {
    final downloadService = Provider.of<DownloadService>(context);
    final downloadedCount = downloadService.getPlaylistDownloadedCount(playlist);
    final isOfflineEnabled = downloadService.isPlaylistOfflineEnabled(playlist.id);
    final isAllDownloaded = downloadService.isPlaylistFullyDownloaded(playlist);
    final isDownloadingPl = downloadService.isDownloadingPlaylist(playlist.id);

    return Container(
      margin: const EdgeInsets.only(bottom: 10),
      decoration: BoxDecoration(
        color: palette.cardBg.withValues(alpha: 0.72),
        borderRadius: BorderRadius.circular(12),
      ),
      child: Theme(
        data: Theme.of(context).copyWith(dividerColor: Colors.transparent),
        child: ExpansionTile(
          tilePadding: EdgeInsets.symmetric(horizontal: isMobile ? 12 : 16, vertical: 4),
          leading: ClipRRect(
            borderRadius: BorderRadius.circular(8),
            child: playlist.tracks.isNotEmpty
                ? CachedNetworkImage(
                    imageUrl: playlist.tracks.first.thumbnailUrl,
                    width: isMobile ? 48 : 52,
                    height: isMobile ? 48 : 52,
                    fit: BoxFit.cover,
                    placeholder: (_, __) => Container(
                      width: isMobile ? 48 : 52,
                      height: isMobile ? 48 : 52,
                      decoration: BoxDecoration(
                        gradient: LinearGradient(
                          colors: [palette.primary, palette.gradientEnd],
                        ),
                      ),
                      child: const Icon(Icons.queue_music, color: Colors.white),
                    ),
                  )
                : Container(
                    width: isMobile ? 48 : 52,
                    height: isMobile ? 48 : 52,
                    decoration: BoxDecoration(
                      gradient: LinearGradient(
                        colors: [palette.primary, palette.gradientEnd],
                      ),
                    ),
                    child: Icon(Icons.queue_music, color: Colors.white, size: isMobile ? 24 : 26),
                  ),
          ),
        title: Text(
          playlist.name,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: TextStyle(
            color: Colors.white,
            fontWeight: FontWeight.bold,
            fontSize: isMobile ? 14 : 15,
          ),
        ),
        subtitle: Text(
          isOfflineEnabled
              ? isAllDownloaded
                  ? '${playlist.tracks.length} músicas • Offline automático'
                  : '${playlist.tracks.length} músicas • $downloadedCount offline (auto)'
              : '${playlist.tracks.length} músicas',
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: TextStyle(
            color: isOfflineEnabled ? palette.accent : Colors.white54,
            fontSize: 12,
          ),
        ),
        trailing: isMobile
            ? Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  if (isDownloadingPl)
                    Padding(
                      padding: const EdgeInsets.only(right: 6),
                      child: SizedBox(
                        width: 18,
                        height: 18,
                        child: CircularProgressIndicator(
                          strokeWidth: 2,
                          color: palette.accent,
                        ),
                      ),
                    )
                  else if (isOfflineEnabled)
                    Padding(
                      padding: const EdgeInsets.only(right: 4),
                      child: Icon(Icons.offline_pin, color: palette.accent, size: 18),
                    ),
                  if (playlist.tracks.isNotEmpty)
                    IconButton(
                      visualDensity: VisualDensity.compact,
                      padding: EdgeInsets.zero,
                      constraints: const BoxConstraints(minWidth: 34, minHeight: 34),
                      icon: Icon(Icons.play_circle_fill, color: palette.primaryLight, size: 30),
                      tooltip: 'Reproduzir Coletânea',
                      onPressed: () => playerService.playPlaylist(playlist),
                    ),
                  PopupMenuButton<String>(
                    icon: const Icon(Icons.more_vert, color: Colors.white70, size: 22),
                    color: palette.sidebarBg,
                    shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
                    onSelected: (action) {
                      switch (action) {
                        case 'download':
                          _handleDownloadPlaylist(playlist, downloadService, playlistService, palette);
                          break;
                        case 'share':
                          _showSharePlaylistDialog(playlist, palette);
                          break;
                        case 'rename':
                          _showRenamePlaylistDialog(playlist, playlistService, palette);
                          break;
                        case 'add_link':
                          _showImportByUrlDialog(context, initialPlaylistId: playlist.id);
                          break;
                        case 'delete':
                          playlistService.deletePlaylist(playlist.id);
                          break;
                      }
                    },
                    itemBuilder: (ctx) => [
                      if (playlist.tracks.isNotEmpty)
                        PopupMenuItem(
                          value: 'download',
                          enabled: !isDownloadingPl,
                          child: Row(
                            children: [
                              Icon(
                                isOfflineEnabled && isAllDownloaded
                                    ? Icons.offline_pin
                                    : Icons.download_for_offline_outlined,
                                color: palette.accent,
                                size: 20,
                              ),
                              const SizedBox(width: 10),
                              Text(
                                isOfflineEnabled && isAllDownloaded
                                    ? 'Offline Ativo (Gerenciar)'
                                    : 'Baixar Biblioteca Offline',
                                style: const TextStyle(color: Colors.white, fontSize: 13),
                              ),
                            ],
                          ),
                        ),
                      const PopupMenuItem(
                        value: 'share',
                        child: Row(
                          children: [
                            Icon(Icons.share_outlined, color: Colors.white70, size: 20),
                            SizedBox(width: 10),
                            Text('Compartilhar Coletânea', style: TextStyle(color: Colors.white, fontSize: 13)),
                          ],
                        ),
                      ),
                      const PopupMenuItem(
                        value: 'rename',
                        child: Row(
                          children: [
                            Icon(Icons.edit_outlined, color: Colors.white70, size: 20),
                            SizedBox(width: 10),
                            Text('Editar Nome', style: TextStyle(color: Colors.white, fontSize: 13)),
                          ],
                        ),
                      ),
                      PopupMenuItem(
                        value: 'add_link',
                        child: Row(
                          children: [
                            Icon(Icons.add_link, color: palette.accent, size: 20),
                            const SizedBox(width: 10),
                            const Text('Adicionar por Link', style: TextStyle(color: Colors.white, fontSize: 13)),
                          ],
                        ),
                      ),
                      const PopupMenuDivider(),
                      const PopupMenuItem(
                        value: 'delete',
                        child: Row(
                          children: [
                            Icon(Icons.delete_outline, color: Colors.redAccent, size: 20),
                            SizedBox(width: 10),
                            Text('Excluir Coletânea', style: TextStyle(color: Colors.redAccent, fontSize: 13)),
                          ],
                        ),
                      ),
                    ],
                  ),
                ],
              )
            : Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  if (playlist.tracks.isNotEmpty)
                    IconButton(
                      icon: isDownloadingPl
                          ? SizedBox(
                              width: 18,
                              height: 18,
                              child: CircularProgressIndicator(
                                strokeWidth: 2,
                                color: palette.accent,
                              ),
                            )
                          : Icon(
                              isOfflineEnabled && isAllDownloaded
                                  ? Icons.offline_pin
                                  : Icons.download_for_offline_outlined,
                              color: isOfflineEnabled ? palette.accent : Colors.white70,
                              size: 21,
                            ),
                      tooltip: isDownloadingPl
                          ? 'Baixando biblioteca ($downloadedCount/${playlist.tracks.length})...'
                          : isOfflineEnabled && isAllDownloaded
                              ? 'Biblioteca offline ativa (novas músicas baixam automaticamente)'
                              : 'Baixar biblioteca inteira para ouvir offline',
                      onPressed: isDownloadingPl
                          ? null
                          : () => _handleDownloadPlaylist(playlist, downloadService, playlistService, palette),
                    ),
                  IconButton(
                    icon: const Icon(Icons.share_outlined, color: Colors.white70, size: 20),
                    tooltip: 'Compartilhar Coletânea',
                    onPressed: () => _showSharePlaylistDialog(playlist, palette),
                  ),
                  IconButton(
                    icon: const Icon(Icons.edit_outlined, color: Colors.white70, size: 20),
                    tooltip: 'Editar Nome da Coletânea',
                    onPressed: () => _showRenamePlaylistDialog(playlist, playlistService, palette),
                  ),
                  IconButton(
                    icon: Icon(Icons.add_link, color: palette.accent, size: 22),
                    tooltip: 'Adicionar música por link',
                    onPressed: () => _showImportByUrlDialog(context, initialPlaylistId: playlist.id),
                  ),
                  if (playlist.tracks.isNotEmpty)
                    IconButton(
                      icon: Icon(Icons.play_circle_fill, color: palette.primaryLight, size: 32),
                      tooltip: 'Reproduzir Coletânea',
                      onPressed: () => playerService.playPlaylist(playlist),
                    ),
                  IconButton(
                    icon: const Icon(Icons.delete_outline, color: Colors.redAccent, size: 22),
                    tooltip: 'Excluir Coletânea',
                    onPressed: () => playlistService.deletePlaylist(playlist.id),
                  ),
                ],
              ),
        children: playlist.tracks.isEmpty
            ? [
                Padding(
                  padding: const EdgeInsets.all(16.0),
                  child: Wrap(
                    alignment: WrapAlignment.center,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: [
                      const Text(
                        'Coletânea vazia. ',
                        style: TextStyle(color: Colors.white38, fontSize: 12),
                      ),
                      TextButton.icon(
                        onPressed: () =>
                            _showImportByUrlDialog(context, initialPlaylistId: playlist.id),
                        icon: Icon(Icons.add_link, size: 16, color: palette.accent),
                        label: Text(
                          'Adicionar música por link',
                          style: TextStyle(color: palette.accent, fontSize: 12),
                        ),
                      ),
                    ],
                  ),
                )
              ]
            : playlist.tracks.map((track) {
                final isTrackDownloaded = downloadService.isDownloaded(track.id);
                final isTrackDownloading = downloadService.isDownloading(track.id);
                return ListTile(
                  dense: true,
                  contentPadding: EdgeInsets.symmetric(horizontal: isMobile ? 12 : 16),
                  leading: ClipRRect(
                    borderRadius: BorderRadius.circular(4),
                    child: CachedNetworkImage(
                      imageUrl: track.thumbnailUrl,
                      width: 40,
                      height: 40,
                      fit: BoxFit.cover,
                    ),
                  ),
                  title: Text(
                    track.title,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(color: Colors.white, fontSize: 13),
                  ),
                  subtitle: Row(
                    children: [
                      if (isTrackDownloading) ...[
                        SizedBox(
                          width: 10,
                          height: 10,
                          child: CircularProgressIndicator(
                            strokeWidth: 1.5,
                            color: palette.accent,
                          ),
                        ),
                        const SizedBox(width: 5),
                      ] else if (isTrackDownloaded) ...[
                        Icon(Icons.offline_pin, color: palette.accent, size: 12),
                        const SizedBox(width: 4),
                      ],
                      Expanded(
                        child: Text(
                          isTrackDownloading
                              ? 'Baixando offline... • ${track.artist}'
                              : track.artist,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            color: (isTrackDownloaded || isTrackDownloading)
                                ? palette.accent
                                : Colors.white54,
                            fontSize: 11,
                          ),
                        ),
                      ),
                    ],
                  ),
                  trailing: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      IconButton(
                        visualDensity: VisualDensity.compact,
                        constraints: const BoxConstraints(minWidth: 32, minHeight: 32),
                        padding: const EdgeInsets.all(4),
                        icon: Icon(Icons.playlist_add, color: palette.primaryLight, size: 19),
                        tooltip: 'Incluir em outra Coletânea',
                        onPressed: () {
                          showDialog(
                            context: context,
                            builder: (ctx) => AddToPlaylistDialog(track: track),
                          );
                        },
                      ),
                      IconButton(
                        visualDensity: VisualDensity.compact,
                        constraints: const BoxConstraints(minWidth: 32, minHeight: 32),
                        padding: const EdgeInsets.all(4),
                        icon: const Icon(Icons.remove_circle_outline, color: Colors.white38, size: 19),
                        tooltip: 'Remover desta Coletânea',
                        onPressed: () =>
                            playlistService.removeTrackFromPlaylist(playlist.id, track.id),
                      ),
                    ],
                  ),
                  onTap: () => playerService.playPlaylist(
                    playlist,
                    startIndex: playlist.tracks.indexOf(track),
                  ),
                );
              }).toList(),
        ),
      ),
    );
  }

  void _showSharePlaylistDialog(Playlist playlist, AppThemePalette palette) {
    final shareCode = PlaylistService.generateShareCode(playlist);
    final shareMessage = PlaylistService.generateShareMessage(playlist);
    final match = RegExp(r'(?:daplayer://playlist/|[?&]daplayer=)([A-Za-z0-9_\-=]+)')
        .firstMatch(shareCode);
    if (match != null) {
      _lastHandledShareCode = match.group(1);
    }

    showDialog(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: palette.cardBg,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(18)),
        title: Row(
          children: [
            Icon(Icons.share, color: palette.accent),
            const SizedBox(width: 10),
            Expanded(
              child: Text(
                'Compartilhar "${playlist.name}"',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(
                  color: Colors.white,
                  fontSize: 17,
                  fontWeight: FontWeight.bold,
                ),
              ),
            ),
          ],
        ),
        content: SizedBox(
          width: 440,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text(
                'Envie esta coletânea (${playlist.tracks.length} músicas) pelo WhatsApp! O link gerado é clicável: quem receber pode clicar direto no link para ouvir todas as músicas em sequência ou importar a coletânea inteira no DaPlayer!',
                style: const TextStyle(color: Colors.white70, fontSize: 12),
              ),
              const SizedBox(height: 14),
              Container(
                padding: const EdgeInsets.all(12),
                decoration: BoxDecoration(
                  color: palette.tileBg,
                  borderRadius: BorderRadius.circular(10),
                  border: Border.all(color: Colors.white12),
                ),
                child: SelectableText(
                  shareCode,
                  maxLines: 3,
                  style: TextStyle(
                    color: palette.accent,
                    fontSize: 11,
                    fontFamily: 'monospace',
                  ),
                ),
              ),
              const SizedBox(height: 16),
              ElevatedButton.icon(
                style: ElevatedButton.styleFrom(
                  backgroundColor: const Color(0xFF25D366),
                  padding: const EdgeInsets.symmetric(vertical: 13),
                  shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
                ),
                onPressed: () async {
                  await Clipboard.setData(ClipboardData(text: shareMessage));
                  final waUri = Uri.parse(
                    'https://wa.me/?text=${Uri.encodeComponent(shareMessage)}',
                  );
                  if (ctx.mounted) Navigator.of(ctx).pop();
                  await launchUrl(waUri, mode: LaunchMode.externalApplication);
                },
                icon: const Icon(Icons.send, color: Colors.white, size: 18),
                label: const Text(
                  'Enviar Direto no WhatsApp',
                  style: TextStyle(color: Colors.white, fontWeight: FontWeight.bold),
                ),
              ),
              const SizedBox(height: 10),
              ElevatedButton.icon(
                style: ElevatedButton.styleFrom(
                  backgroundColor: palette.primary,
                  padding: const EdgeInsets.symmetric(vertical: 13),
                  shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
                ),
                onPressed: () async {
                  final messenger = ScaffoldMessenger.of(context);
                  await Clipboard.setData(ClipboardData(text: shareCode));
                  if (ctx.mounted) Navigator.of(ctx).pop();
                  messenger.showSnackBar(
                    SnackBar(
                      content: const Text(
                        'Link clicável da coletânea copiado!',
                      ),
                      backgroundColor: palette.primary,
                    ),
                  );
                },
                icon: const Icon(Icons.link, color: Colors.white, size: 18),
                label: const Text(
                  'Copiar Link Clicável da Coletânea',
                  style: TextStyle(color: Colors.white, fontWeight: FontWeight.bold),
                ),
              ),
              const SizedBox(height: 10),
              OutlinedButton.icon(
                style: OutlinedButton.styleFrom(
                  foregroundColor: palette.accent,
                  side: BorderSide(color: palette.accent),
                  padding: const EdgeInsets.symmetric(vertical: 13),
                  shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
                ),
                onPressed: () async {
                  final messenger = ScaffoldMessenger.of(context);
                  await Clipboard.setData(ClipboardData(text: shareMessage));
                  if (ctx.mounted) Navigator.of(ctx).pop();
                  messenger.showSnackBar(
                    SnackBar(
                      content: const Text(
                        'Mensagem completa com links clicáveis copiada!',
                      ),
                      backgroundColor: palette.primary,
                    ),
                  );
                },
                icon: const Icon(Icons.chat_bubble_outline, size: 18),
                label: const Text(
                  'Copiar Lista com Links (WhatsApp / Telegram)',
                  style: TextStyle(fontWeight: FontWeight.bold),
                ),
              ),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(),
            child: const Text('Fechar', style: TextStyle(color: Colors.white54)),
          ),
        ],
      ),
    );
  }

  void _showRenamePlaylistDialog(
    Playlist playlist,
    PlaylistService playlistService,
    AppThemePalette palette,
  ) {
    final nameCtrl = TextEditingController(text: playlist.name);
    showDialog(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: palette.cardBg,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
        title: const Text('Editar Nome da Coletânea', style: TextStyle(color: Colors.white)),
        content: TextField(
          controller: nameCtrl,
          autofocus: true,
          style: const TextStyle(color: Colors.white),
          decoration: InputDecoration(
            hintText: 'Novo nome da coletânea',
            hintStyle: const TextStyle(color: Colors.white38),
            filled: true,
            fillColor: palette.tileBg,
            border: OutlineInputBorder(
              borderRadius: BorderRadius.circular(10),
              borderSide: BorderSide.none,
            ),
          ),
          onSubmitted: (val) async {
            if (val.trim().isNotEmpty) {
              await playlistService.renamePlaylist(playlist.id, val.trim());
              if (ctx.mounted) Navigator.of(ctx).pop();
            }
          },
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(),
            child: const Text('Cancelar', style: TextStyle(color: Colors.white60)),
          ),
          ElevatedButton(
            style: ElevatedButton.styleFrom(
              backgroundColor: palette.primary,
            ),
            onPressed: () async {
              if (nameCtrl.text.trim().isNotEmpty) {
                await playlistService.renamePlaylist(playlist.id, nameCtrl.text.trim());
                if (ctx.mounted) Navigator.of(ctx).pop();
              }
            },
            child: const Text('Salvar', style: TextStyle(color: Colors.white)),
          ),
        ],
      ),
    );
  }

  Widget _buildTrackTile(
    Track track,
    AudioPlayerService playerService,
    List<Track> queue,
    AppThemePalette palette,
  ) {
    final downloadService = Provider.of<DownloadService>(context);
    final isCurrent = playerService.currentTrack?.id == track.id;
    final isDownloaded = downloadService.isDownloaded(track.id);

    return Container(
      margin: const EdgeInsets.only(bottom: 4),
      decoration: BoxDecoration(
        color: isCurrent ? palette.activeTileBg.withValues(alpha: 0.75) : Colors.transparent,
        borderRadius: BorderRadius.circular(10),
      ),
      child: ListTile(
        contentPadding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
        leading: ClipRRect(
          borderRadius: BorderRadius.circular(6),
          child: CachedNetworkImage(
            imageUrl: track.thumbnailUrl,
            width: 50,
            height: 50,
            fit: BoxFit.cover,
            placeholder: (context, url) => Container(
              width: 50,
              height: 50,
              color: Colors.white10,
              child: const Icon(Icons.music_note, color: Colors.white30),
            ),
          ),
        ),
        title: Text(
          track.title,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: TextStyle(
            color: isCurrent ? palette.primaryLight : Colors.white,
            fontWeight: FontWeight.w600,
            fontSize: 14,
          ),
        ),
        subtitle: isCurrent && playerService.isBuffering
            ? Text(
                'Carregando áudio... • ${track.artist}',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(color: palette.accent, fontSize: 12, fontWeight: FontWeight.w500),
              )
            : Row(
                children: [
                  if (isDownloaded) ...[
                    Icon(Icons.offline_pin, color: palette.accent, size: 13),
                    const SizedBox(width: 4),
                  ],
                  Expanded(
                    child: Text(
                      track.artist,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        color: isDownloaded ? palette.accent : Colors.white54,
                        fontSize: 12,
                      ),
                    ),
                  ),
                ],
              ),
        trailing: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            IconButton(
              visualDensity: VisualDensity.compact,
              constraints: const BoxConstraints(minWidth: 34, minHeight: 34),
              padding: const EdgeInsets.all(4),
              icon: const Icon(Icons.playlist_add, color: Colors.white70, size: 22),
              tooltip: 'Adicionar à Coletânea',
              onPressed: () {
                showDialog(
                  context: context,
                  builder: (ctx) => AddToPlaylistDialog(track: track),
                );
              },
            ),
            IconButton(
              visualDensity: VisualDensity.compact,
              constraints: const BoxConstraints(minWidth: 36, minHeight: 36),
              padding: const EdgeInsets.all(4),
              icon: isCurrent && playerService.isBuffering
                  ? SizedBox(
                      width: 24,
                      height: 24,
                      child: CircularProgressIndicator(
                        strokeWidth: 2.2,
                        color: palette.accent,
                      ),
                    )
                  : Icon(
                      isCurrent && playerService.isPlaying
                          ? Icons.pause_circle_filled
                          : Icons.play_circle_filled,
                      color: palette.primaryLight,
                      size: 30,
                    ),
              onPressed: () {
                if (isCurrent) {
                  playerService.togglePlayPause();
                } else {
                  playerService.playQueue(queue, startIndex: queue.indexOf(track));
                }
              },
            ),
          ],
        ),
        onTap: () {
          playerService.playQueue(queue, startIndex: queue.indexOf(track));
        },
      ),
    );
  }

  void _showCreatePlaylistDialog(PlaylistService playlistService, AppThemePalette palette) {
    final nameCtrl = TextEditingController();
    showDialog(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: palette.cardBg,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
        title: const Text('Criar Nova Coletânea', style: TextStyle(color: Colors.white)),
        content: TextField(
          controller: nameCtrl,
          autofocus: true,
          style: const TextStyle(color: Colors.white),
          decoration: InputDecoration(
            hintText: 'Nome da coletânea (ex: Minhas Favoritas)',
            hintStyle: const TextStyle(color: Colors.white38),
            filled: true,
            fillColor: palette.tileBg,
            border: OutlineInputBorder(
              borderRadius: BorderRadius.circular(10),
              borderSide: BorderSide.none,
            ),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(),
            child: const Text('Cancelar', style: TextStyle(color: Colors.white60)),
          ),
          ElevatedButton(
            style: ElevatedButton.styleFrom(
              backgroundColor: palette.primary,
            ),
            onPressed: () async {
              if (nameCtrl.text.trim().isNotEmpty) {
                await playlistService.createPlaylist(nameCtrl.text.trim());
                if (ctx.mounted) Navigator.of(ctx).pop();
              }
            },
            child: const Text('Criar', style: TextStyle(color: Colors.white)),
          ),
        ],
      ),
    );
  }
}
