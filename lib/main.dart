import 'dart:io';
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import 'package:window_manager/window_manager.dart';
import 'package:audio_service/audio_service.dart';

import 'services/youtube_service.dart';
import 'services/download_service.dart';
import 'services/update_service.dart';
import 'services/tray_service.dart';
import 'services/audio_player_service.dart';
import 'services/playlist_service.dart';
import 'services/mobile_audio_handler.dart';
import 'repositories/auth_repository.dart';
import 'providers/auth_provider.dart';
import 'providers/theme_provider.dart';
import 'services/database_service.dart';
import 'screens/auth_screen.dart';
import 'screens/main_screen.dart';
import 'package:just_audio_media_kit/just_audio_media_kit.dart';

void main() async {
  WidgetsFlutterBinding.ensureInitialized();
  DatabaseService.initialize();
  if (Platform.isWindows) {
    // just_audio não tem implementação nativa no Windows: usa libmpv via media_kit
    JustAudioMediaKit.ensureInitialized(windows: true, linux: false);
  }

  final ytService = YouTubeService();
  final trayService = TrayService();
  final downloadService = DownloadService.instance;
  final playerService = AudioPlayerService(
    ytService: ytService,
    trayService: trayService,
  );
  final playlistService = PlaylistService();

  // Configuração para Mobile (Android e iOS) - MediaSession & Tela de Bloqueio
  if (Platform.isAndroid || Platform.isIOS) {
    try {
      final audioHandler = await AudioService.init(
        builder: () => DaPlayerAudioHandler(
          onPlay: playerService.resume,
          onPause: playerService.pause,
          onNext: playerService.next,
          onPrevious: playerService.previous,
          onSeek: playerService.seek,
          onPlayPlaylist: playerService.playPlaylist,
          onPlayQueue: playerService.playQueue,
          getCurrentQueue: () => playerService.queue,
          playlistService: playlistService,
          downloadService: downloadService,
          ytService: ytService,
        ),
        config: const AudioServiceConfig(
          androidNotificationChannelId: 'com.daplayer.daplayer.channel.audio',
          androidNotificationChannelName: 'DaPlayer Reprodução',
          androidNotificationChannelDescription: 'Controles de reprodução de música',
          androidNotificationOngoing: false,
          androidStopForegroundOnPause: false,
          androidNotificationIcon: 'mipmap/ic_launcher',
          notificationColor: Color(0xFF9D4EDD),
        ),
      );
      playerService.attachMobileHandler(audioHandler);
    } catch (e) {
      debugPrint('Erro ao inicializar AudioService: $e');
    }
  }

  // Configuração para Desktop (Linux, Windows, macOS)
  if (Platform.isLinux || Platform.isWindows || Platform.isMacOS) {
    await windowManager.ensureInitialized();

    const windowOptions = WindowOptions(
      size: Size(1180, 750),
      minimumSize: Size(850, 580),
      center: true,
      backgroundColor: Colors.transparent,
      skipTaskbar: false,
      title: 'DaPlayer',
    );

    await windowManager.waitUntilReadyToShow(windowOptions, () async {
      await windowManager.show();
      await windowManager.focus();
    });

    // Impede o fechamento total imediato para esconder na bandeja
    await windowManager.setPreventClose(true);

    // Conecta a bandeja para restaurar ou ocultar a janela
    await trayService.initTray(
      onPlayPause: playerService.togglePlayPause,
      onNext: playerService.next,
      onPrevious: playerService.previous,
      onTrayClick: () async {
        final isVisible = await windowManager.isVisible();
        if (isVisible) {
          await windowManager.hide();
        } else {
          await windowManager.show();
          await windowManager.focus();
        }
      },
      onOpenFullPlayer: () async {
        await windowManager.show();
        await windowManager.focus();
      },
    );
  }

  final authRepository = LocalSqliteAuthRepository();
  final authProvider = AuthProvider(repository: authRepository);
  final themeProvider = ThemeProvider();

  // Sincroniza automaticamente as coletâneas do usuário com o PostgreSQL (Neon) ao logar/deslogar
  authProvider.addListener(() {
    playlistService.setActiveUser(authProvider.currentUser?.id);
  });

  runApp(
    MultiProvider(
      providers: [
        ChangeNotifierProvider<AudioPlayerService>.value(value: playerService),
        ChangeNotifierProvider<PlaylistService>.value(value: playlistService),
        ChangeNotifierProvider<DownloadService>.value(value: downloadService),
        ChangeNotifierProvider<UpdateService>.value(value: UpdateService.instance),
        ChangeNotifierProvider<AuthProvider>.value(value: authProvider),
        ChangeNotifierProvider<ThemeProvider>.value(value: themeProvider),
      ],
      child: const DaPlayerApp(),
    ),
  );
}

class DaPlayerApp extends StatefulWidget {
  const DaPlayerApp({super.key});

  @override
  State<DaPlayerApp> createState() => _DaPlayerAppState();
}

class _DaPlayerAppState extends State<DaPlayerApp> with WindowListener {
  @override
  void initState() {
    super.initState();
    if (Platform.isLinux || Platform.isWindows || Platform.isMacOS) {
      windowManager.addListener(this);
    }
  }

  @override
  void dispose() {
    if (Platform.isLinux || Platform.isWindows || Platform.isMacOS) {
      windowManager.removeListener(this);
    }
    super.dispose();
  }

  // Intercepta quando o usuário clica no "X" para minimizar para a bandeja
  @override
  void onWindowClose() async {
    await windowManager.hide();
  }

  @override
  Widget build(BuildContext context) {
    final themeProvider = Provider.of<ThemeProvider>(context);
    final authProvider = Provider.of<AuthProvider>(context);
    final palette = themeProvider.current;

    Widget homeScreen;
    if (authProvider.isInitializing) {
      homeScreen = Scaffold(
        backgroundColor: const Color(0xFF121212),
        body: Center(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Container(
                width: 68,
                height: 68,
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  gradient: LinearGradient(
                    colors: [palette.primaryLight, palette.primary],
                  ),
                ),
                child: const Icon(Icons.graphic_eq_rounded, color: Colors.white, size: 36),
              ),
              const SizedBox(height: 18),
              SizedBox(
                width: 24,
                height: 24,
                child: CircularProgressIndicator(
                  strokeWidth: 2.2,
                  color: palette.primaryLight,
                ),
              ),
            ],
          ),
        ),
      );
    } else if (!authProvider.isAuthenticated) {
      homeScreen = const AuthScreen();
    } else {
      homeScreen = const MainScreen();
    }

    return MaterialApp(
      title: 'DaPlayer',
      debugShowCheckedModeBanner: false,
      theme: themeProvider.current.toThemeData(),
      home: homeScreen,
    );
  }
}
