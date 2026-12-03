import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import 'package:audio_video_progress_bar/audio_video_progress_bar.dart';
import 'package:cached_network_image/cached_network_image.dart';
import '../services/audio_player_service.dart';
import '../services/download_service.dart';
import '../providers/theme_provider.dart';

class BottomPlayerBar extends StatelessWidget {
  const BottomPlayerBar({super.key});

  @override
  Widget build(BuildContext context) {
    final playerService = Provider.of<AudioPlayerService>(context);
    final downloadService = Provider.of<DownloadService>(context);
    final palette = Provider.of<ThemeProvider>(context).current;
    final track = playerService.currentTrack;

    if (track == null) {
      return const SizedBox.shrink();
    }

    final isMobile = MediaQuery.of(context).size.width < 720;
    final isOffline =
        playerService.isPlayingOffline || downloadService.isDownloaded(track.id);

    if (isMobile) {
      return _buildSpotifyMobileMiniPlayer(
        context: context,
        playerService: playerService,
        palette: palette,
        isOffline: isOffline,
      );
    }

    return _buildSpotifyDesktopBar(
      context: context,
      playerService: playerService,
      palette: palette,
      isOffline: isOffline,
    );
  }

  /// Mini-player flutuante compacto estilo Spotify Mobile
  Widget _buildSpotifyMobileMiniPlayer({
    required BuildContext context,
    required AudioPlayerService playerService,
    required AppThemePalette palette,
    required bool isOffline,
  }) {
    final track = playerService.currentTrack!;
    final totalMs = playerService.duration.inMilliseconds;
    final posMs = playerService.position.inMilliseconds;
    final progressVal = totalMs > 0 ? (posMs / totalMs).clamp(0.0, 1.0) : 0.0;

    return GestureDetector(
      onTap: () => _openExpandedPlayerSheet(context),
      child: Container(
        margin: const EdgeInsets.fromLTRB(8, 2, 8, 6),
        decoration: BoxDecoration(
          color: Color.alphaBlend(
            palette.primary.withValues(alpha: 0.22),
            const Color(0xFF1F1F26),
          ),
          borderRadius: BorderRadius.circular(10),
          boxShadow: [
            BoxShadow(
              color: Colors.black.withValues(alpha: 0.45),
              blurRadius: 12,
              offset: const Offset(0, 4),
            ),
          ],
        ),
        child: ClipRRect(
          borderRadius: BorderRadius.circular(10),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(10, 8, 6, 8),
                child: Row(
                  children: [
                    ClipRRect(
                      borderRadius: BorderRadius.circular(6),
                      child: CachedNetworkImage(
                        imageUrl: track.thumbnailUrl,
                        width: 44,
                        height: 44,
                        fit: BoxFit.cover,
                        placeholder: (_, __) => Container(
                          width: 44,
                          height: 44,
                          color: Colors.white10,
                          child: const Icon(Icons.music_note, color: Colors.white38, size: 20),
                        ),
                        errorWidget: (_, __, ___) => Container(
                          width: 44,
                          height: 44,
                          color: Colors.white10,
                          child: const Icon(Icons.music_note, color: Colors.white38, size: 20),
                        ),
                      ),
                    ),
                    const SizedBox(width: 11),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Text(
                            track.title,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(
                              color: Colors.white,
                              fontSize: 13.5,
                              fontWeight: FontWeight.w700,
                            ),
                          ),
                          const SizedBox(height: 2),
                          if (playerService.isBuffering)
                            Text(
                              playerService.bufferPercent > 0
                                  ? 'Carregando (${playerService.bufferPercent}%)...'
                                  : 'Carregando áudio...',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                color: palette.accent,
                                fontSize: 11.5,
                                fontWeight: FontWeight.w600,
                              ),
                            )
                          else
                            Row(
                              children: [
                                if (isOffline) ...[
                                  Icon(Icons.offline_pin, color: palette.accent, size: 12),
                                  const SizedBox(width: 4),
                                ],
                                Expanded(
                                  child: Text(
                                    track.artist,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: const TextStyle(
                                      color: Colors.white70,
                                      fontSize: 11.5,
                                    ),
                                  ),
                                ),
                              ],
                            ),
                        ],
                      ),
                    ),
                    IconButton(
                      visualDensity: VisualDensity.compact,
                      icon: playerService.isBuffering
                          ? SizedBox(
                              width: 20,
                              height: 20,
                              child: CircularProgressIndicator(
                                strokeWidth: 2,
                                color: Colors.white,
                              ),
                            )
                          : Icon(
                              playerService.isPlaying
                                  ? Icons.pause_rounded
                                  : Icons.play_arrow_rounded,
                              color: Colors.white,
                              size: 30,
                            ),
                      onPressed: () => playerService.togglePlayPause(),
                    ),
                    IconButton(
                      visualDensity: VisualDensity.compact,
                      icon: const Icon(
                        Icons.skip_next_rounded,
                        color: Colors.white70,
                        size: 26,
                      ),
                      onPressed: () => playerService.next(),
                    ),
                  ],
                ),
              ),
              // Barra de progresso fina na base (exatamente como o Spotify)
              if (playerService.isBuffering)
                LinearProgressIndicator(
                  minHeight: 2.5,
                  backgroundColor: Colors.white12,
                  valueColor: AlwaysStoppedAnimation<Color>(palette.accent),
                )
              else
                LinearProgressIndicator(
                  value: progressVal,
                  minHeight: 2.5,
                  backgroundColor: Colors.white12,
                  valueColor: const AlwaysStoppedAnimation<Color>(Colors.white),
                ),
            ],
          ),
        ),
      ),
    );
  }

  /// Modal expandido "Tocando Agora" estilo Spotify ao tocar no mini-player mobile
  void _openExpandedPlayerSheet(BuildContext context) {
    showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      builder: (ctx) {
        return Consumer2<AudioPlayerService, ThemeProvider>(
          builder: (context, playerService, themeProvider, _) {
            final palette = themeProvider.current;
            final track = playerService.currentTrack;
            if (track == null) return const SizedBox.shrink();
            final downloadService = Provider.of<DownloadService>(context);
            final isOffline =
                playerService.isPlayingOffline || downloadService.isDownloaded(track.id);

            return Container(
              height: MediaQuery.of(context).size.height * 0.88,
              decoration: BoxDecoration(
                gradient: LinearGradient(
                  begin: Alignment.topCenter,
                  end: Alignment.bottomCenter,
                  colors: [
                    Color.alphaBlend(
                      palette.primary.withValues(alpha: 0.45),
                      const Color(0xFF16161C),
                    ),
                    const Color(0xFF121212),
                  ],
                ),
                borderRadius: const BorderRadius.vertical(top: Radius.circular(24)),
              ),
              child: SafeArea(
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 14),
                  child: Column(
                    children: [
                      // Alça superior
                      Container(
                        width: 40,
                        height: 4,
                        decoration: BoxDecoration(
                          color: Colors.white24,
                          borderRadius: BorderRadius.circular(2),
                        ),
                      ),
                      const SizedBox(height: 12),
                      Row(
                        mainAxisAlignment: MainAxisAlignment.spaceBetween,
                        children: [
                          IconButton(
                            icon: const Icon(Icons.keyboard_arrow_down_rounded, color: Colors.white, size: 30),
                            onPressed: () => Navigator.of(ctx).pop(),
                          ),
                          Column(
                            children: [
                              const Text(
                                'TOCANDO AGORA',
                                style: TextStyle(
                                  color: Colors.white60,
                                  fontSize: 10.5,
                                  fontWeight: FontWeight.w700,
                                  letterSpacing: 1.2,
                                ),
                              ),
                              if (isOffline)
                                Text(
                                  'Offline • Sem gastar dados',
                                  style: TextStyle(
                                    color: palette.accent,
                                    fontSize: 11,
                                    fontWeight: FontWeight.w600,
                                  ),
                                ),
                            ],
                          ),
                          const SizedBox(width: 48),
                        ],
                      ),
                      const Spacer(),
                      // Capa grande central estilo Spotify
                      ClipRRect(
                        borderRadius: BorderRadius.circular(14),
                        child: AspectRatio(
                          aspectRatio: 1,
                          child: CachedNetworkImage(
                            imageUrl: track.thumbnailUrl,
                            fit: BoxFit.cover,
                            placeholder: (_, __) => Container(
                              color: Colors.white10,
                              child: const Icon(Icons.music_note, color: Colors.white30, size: 64),
                            ),
                          ),
                        ),
                      ),
                      const Spacer(),
                      // Título e Artista
                      Align(
                        alignment: Alignment.centerLeft,
                        child: Text(
                          track.title,
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                            color: Colors.white,
                            fontSize: 21,
                            fontWeight: FontWeight.w800,
                            letterSpacing: -0.4,
                          ),
                        ),
                      ),
                      const SizedBox(height: 4),
                      Align(
                        alignment: Alignment.centerLeft,
                        child: Text(
                          track.artist,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(color: Colors.white60, fontSize: 15),
                        ),
                      ),
                      const SizedBox(height: 22),
                      // Barra de progresso interativa
                      ProgressBar(
                        progress: playerService.position,
                        total: playerService.duration,
                        buffered: playerService.bufferedPosition > playerService.position
                            ? playerService.bufferedPosition
                            : playerService.position,
                        progressBarColor: Colors.white,
                        baseBarColor: Colors.white24,
                        bufferedBarColor: Colors.white38,
                        thumbColor: Colors.white,
                        barHeight: 4,
                        thumbRadius: 6,
                        timeLabelTextStyle: const TextStyle(
                          color: Colors.white60,
                          fontSize: 12,
                        ),
                        onSeek: playerService.seek,
                      ),
                      const SizedBox(height: 18),
                      // Controles grandes estilo Spotify
                      Row(
                        mainAxisAlignment: MainAxisAlignment.spaceEvenly,
                        children: [
                          IconButton(
                            icon: const Icon(Icons.skip_previous_rounded, color: Colors.white),
                            iconSize: 40,
                            onPressed: () => playerService.previous(),
                          ),
                          GestureDetector(
                            onTap: () => playerService.togglePlayPause(),
                            child: Container(
                              width: 66,
                              height: 66,
                              decoration: const BoxDecoration(
                                color: Colors.white,
                                shape: BoxShape.circle,
                              ),
                              child: Center(
                                child: playerService.isBuffering
                                    ? const SizedBox(
                                        width: 26,
                                        height: 26,
                                        child: CircularProgressIndicator(
                                          strokeWidth: 2.5,
                                          color: Colors.black,
                                        ),
                                      )
                                    : Icon(
                                        playerService.isPlaying
                                            ? Icons.pause_rounded
                                            : Icons.play_arrow_rounded,
                                        color: Colors.black,
                                        size: 38,
                                      ),
                              ),
                            ),
                          ),
                          IconButton(
                            icon: const Icon(Icons.skip_next_rounded, color: Colors.white),
                            iconSize: 40,
                            onPressed: () => playerService.next(),
                          ),
                        ],
                      ),
                      const SizedBox(height: 18),
                    ],
                  ),
                ),
              ),
            );
          },
        );
      },
    );
  }

  /// Barra inferior clean estilo Spotify Desktop
  Widget _buildSpotifyDesktopBar({
    required BuildContext context,
    required AudioPlayerService playerService,
    required AppThemePalette palette,
    required bool isOffline,
  }) {
    final track = playerService.currentTrack!;

    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 10),
      decoration: BoxDecoration(
        color: const Color(0xFF18181D),
        border: Border(
          top: BorderSide(color: Colors.white.withValues(alpha: 0.06), width: 1),
        ),
      ),
      child: Row(
        children: [
          // Esquerda: Capa + Título + Artista
          SizedBox(
            width: 280,
            child: Row(
              children: [
                ClipRRect(
                  borderRadius: BorderRadius.circular(6),
                  child: CachedNetworkImage(
                    imageUrl: track.thumbnailUrl,
                    width: 52,
                    height: 52,
                    fit: BoxFit.cover,
                    placeholder: (_, __) => Container(
                      width: 52,
                      height: 52,
                      color: Colors.white10,
                      child: const Icon(Icons.music_note, color: Colors.white30),
                    ),
                    errorWidget: (_, __, ___) => Container(
                      width: 52,
                      height: 52,
                      color: Colors.white10,
                      child: const Icon(Icons.music_note, color: Colors.white30),
                    ),
                  ),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(
                        track.title,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          color: Colors.white,
                          fontSize: 13.5,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                      const SizedBox(height: 3),
                      if (playerService.isBuffering)
                        Text(
                          playerService.bufferPercent > 0
                              ? 'Carregando (${playerService.bufferPercent}%)...'
                              : 'Carregando áudio...',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            color: palette.accent,
                            fontSize: 11.5,
                            fontWeight: FontWeight.w600,
                          ),
                        )
                      else
                        Row(
                          children: [
                            if (isOffline) ...[
                              Icon(Icons.offline_pin, color: palette.accent, size: 13),
                              const SizedBox(width: 4),
                            ],
                            Expanded(
                              child: Text(
                                isOffline ? '${track.artist} • Offline' : track.artist,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  color: isOffline ? palette.accent : Colors.white60,
                                  fontSize: 12,
                                ),
                              ),
                            ),
                          ],
                        ),
                    ],
                  ),
                ),
              ],
            ),
          ),

          // Centro: Controles + Barra de Progresso estilo Spotify
          Expanded(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Row(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    IconButton(
                      visualDensity: VisualDensity.compact,
                      icon: const Icon(Icons.skip_previous_rounded, color: Colors.white70),
                      iconSize: 28,
                      tooltip: 'Música Anterior',
                      onPressed: () => playerService.previous(),
                    ),
                    const SizedBox(width: 8),
                    GestureDetector(
                      onTap: () => playerService.togglePlayPause(),
                      child: Container(
                        width: 38,
                        height: 38,
                        decoration: const BoxDecoration(
                          color: Colors.white,
                          shape: BoxShape.circle,
                        ),
                        child: Center(
                          child: playerService.isBuffering
                              ? const SizedBox(
                                  width: 18,
                                  height: 18,
                                  child: CircularProgressIndicator(
                                    strokeWidth: 2,
                                    color: Colors.black,
                                  ),
                                )
                              : Icon(
                                  playerService.isPlaying
                                      ? Icons.pause_rounded
                                      : Icons.play_arrow_rounded,
                                  color: Colors.black,
                                  size: 24,
                                ),
                        ),
                      ),
                    ),
                    const SizedBox(width: 8),
                    IconButton(
                      visualDensity: VisualDensity.compact,
                      icon: const Icon(Icons.skip_next_rounded, color: Colors.white70),
                      iconSize: 28,
                      tooltip: 'Próxima Música',
                      onPressed: () => playerService.next(),
                    ),
                  ],
                ),
                const SizedBox(height: 2),
                ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 520),
                  child: ProgressBar(
                    progress: playerService.position,
                    total: playerService.duration,
                    buffered: playerService.bufferedPosition > playerService.position
                        ? playerService.bufferedPosition
                        : playerService.position,
                    progressBarColor: Colors.white,
                    baseBarColor: Colors.white.withValues(alpha: 0.16),
                    bufferedBarColor: palette.accent.withValues(alpha: 0.45),
                    thumbColor: Colors.white,
                    barHeight: 3.2,
                    thumbRadius: 5,
                    timeLabelLocation: TimeLabelLocation.sides,
                    timeLabelTextStyle: const TextStyle(
                      color: Colors.white54,
                      fontSize: 11,
                    ),
                    onSeek: (duration) => playerService.seek(duration),
                  ),
                ),
              ],
            ),
          ),

          // Direita: Controle de Volume
          SizedBox(
            width: 160,
            child: Row(
              mainAxisAlignment: MainAxisAlignment.end,
              children: [
                Icon(
                  playerService.volume == 0
                      ? Icons.volume_off_rounded
                      : playerService.volume < 0.5
                          ? Icons.volume_down_rounded
                          : Icons.volume_up_rounded,
                  color: Colors.white60,
                  size: 20,
                ),
                SizedBox(
                  width: 100,
                  child: SliderTheme(
                    data: SliderTheme.of(context).copyWith(
                      thumbShape: const RoundSliderThumbShape(enabledThumbRadius: 5),
                      trackHeight: 3,
                      activeTrackColor: Colors.white,
                      inactiveTrackColor: Colors.white12,
                      thumbColor: Colors.white,
                    ),
                    child: Slider(
                      value: playerService.volume,
                      min: 0.0,
                      max: 1.0,
                      onChanged: (val) => playerService.setVolume(val),
                    ),
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}
