import 'dart:convert';
import 'dart:io';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:url_launcher/url_launcher.dart';

class AppUpdateInfo {
  final String currentVersion;
  final String latestVersion;
  final String tagName;
  final String releaseName;
  final String releaseNotes;
  final String releasePageUrl;
  final String? downloadUrl;
  final String? assetName;
  final int assetSizeBytes;

  const AppUpdateInfo({
    required this.currentVersion,
    required this.latestVersion,
    required this.tagName,
    required this.releaseName,
    required this.releaseNotes,
    required this.releasePageUrl,
    this.downloadUrl,
    this.assetName,
    this.assetSizeBytes = 0,
  });

  bool get hasDirectDownload => downloadUrl != null && downloadUrl!.isNotEmpty;
}

enum UpdateInstallStatus {
  started,
  needsPermission,
  downloadedToFolder,
  openedReleasePage,
  failed,
}

class UpdateInstallResult {
  final UpdateInstallStatus status;
  final String message;
  final String? downloadedFilePath;

  const UpdateInstallResult({
    required this.status,
    required this.message,
    this.downloadedFilePath,
  });
}

/// Serviço de auto-atualização via GitHub Releases (Android, Windows e Linux)
class UpdateService extends ChangeNotifier {
  static final UpdateService instance = UpdateService._internal();
  UpdateService._internal();

  static const String repoOwner = 'jhonathanvitor';
  static const String repoName = 'daplayer';

  /// Versão padrão embutida na compilação (pode ser sobrescrita via --dart-define=APP_VERSION=x.y.z)
  static const String _fallbackVersion = '1.0.2';
  static const String _compileTimeVersion = String.fromEnvironment(
    'APP_VERSION',
    defaultValue: '',
  );
  static const String _dismissedTagKey = 'daplayer_dismissed_update_tag';
  static const String _installedTagKey = 'daplayer_installed_update_tag';

  static const MethodChannel _updaterChannel = MethodChannel(
    'com.daplayer.daplayer/updater',
  );

  String? _cachedCurrentVersion;
  AppUpdateInfo? _availableUpdate;
  bool _isChecking = false;
  bool _hasAutoPromptedThisSession = false;

  AppUpdateInfo? get availableUpdate => _availableUpdate;
  bool get hasUpdate => _availableUpdate != null;
  bool get isChecking => _isChecking;

  /// Salva que o usuário dispensou esta versão (evita ficar pedindo toda hora ao abrir)
  Future<void> dismissUpdate(String tagName) async {
    _hasAutoPromptedThisSession = true;
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(_dismissedTagKey, tagName);
    } catch (_) {}
  }

  /// Salva que o usuário já iniciou a instalação desta tag (evita loop de atualização)
  Future<void> markUpdateInstallStarted(String tagName) async {
    _hasAutoPromptedThisSession = true;
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(_installedTagKey, tagName);
    } catch (_) {}
  }

  /// Verifica se o modal de atualização deve abrir automaticamente (silencioso)
  Future<bool> shouldAutoPrompt(AppUpdateInfo info) async {
    if (_hasAutoPromptedThisSession) return false;
    try {
      final prefs = await SharedPreferences.getInstance();
      final dismissedTag = prefs.getString(_dismissedTagKey);
      final installedTag = prefs.getString(_installedTagKey);
      if (dismissedTag == info.tagName || installedTag == info.tagName) {
        return false;
      }
    } catch (_) {}
    _hasAutoPromptedThisSession = true;
    return true;
  }

  /// Retorna a versão instalada atualmente (lida nativamente no Android ou via APP_VERSION no Desktop)
  Future<String> getCurrentVersion() async {
    if (_cachedCurrentVersion != null) return _cachedCurrentVersion!;

    if (Platform.isAndroid) {
      try {
        final v = await _updaterChannel.invokeMethod<String>('getAppVersion');
        if (v != null && v.trim().isNotEmpty) {
          _cachedCurrentVersion = _extractSemver(v) ?? v.trim();
          return _cachedCurrentVersion!;
        }
      } catch (e) {
        debugPrint('Aviso ao obter versão Android: $e');
      }
    }

    final resolved = _compileTimeVersion.trim().isNotEmpty
        ? _compileTimeVersion.trim()
        : _fallbackVersion;
    _cachedCurrentVersion = _extractSemver(resolved) ?? resolved;
    return _cachedCurrentVersion!;
  }

  static String? _extractSemver(String raw) {
    final match = RegExp(r'(\d+\.\d+(?:\.\d+)?)').firstMatch(raw);
    if (match == null) return null;
    final found = match.group(1)!;
    final parts = found.split('.');
    if (parts.length == 2) return '$found.0';
    return found;
  }

  /// Compara duas versões semânticas (ex: "1.0.2" > "1.0.1")
  static bool isNewerVersion(String remote, String current) {
    final rClean = _extractSemver(remote);
    final cClean = _extractSemver(current);
    if (rClean == null || cClean == null) return false;

    final rParts = rClean.split('.').map((e) => int.tryParse(e) ?? 0).toList();
    final cParts = cClean.split('.').map((e) => int.tryParse(e) ?? 0).toList();

    final maxLen = rParts.length > cParts.length ? rParts.length : cParts.length;
    for (int i = 0; i < maxLen; i++) {
      final r = i < rParts.length ? rParts[i] : 0;
      final c = i < cParts.length ? cParts[i] : 0;
      if (r > c) return true;
      if (r < c) return false;
    }
    return false;
  }

  /// Consulta a última Release publicada no GitHub Releases
  Future<AppUpdateInfo?> checkForUpdate({bool forceNotify = false}) async {
    if (_isChecking) return _availableUpdate;
    _isChecking = true;
    if (forceNotify) notifyListeners();

    try {
      final currentVersion = await getCurrentVersion();
      Map<String, dynamic>? releaseJson;

      final headers = {
        'Accept': 'application/vnd.github+json',
        'User-Agent': 'DaPlayer/$currentVersion',
      };

      // 1. Tenta o endpoint oficial /releases/latest
      final latestUri = Uri.parse(
        'https://api.github.com/repos/$repoOwner/$repoName/releases/latest',
      );
      final latestResp = await http
          .get(latestUri, headers: headers)
          .timeout(const Duration(seconds: 12));

      if (latestResp.statusCode == 200) {
        releaseJson = json.decode(latestResp.body) as Map<String, dynamic>;
      } else {
        // 2. Fallback: lista a release mais recente (caso esteja marcada como prerelease)
        final listUri = Uri.parse(
          'https://api.github.com/repos/$repoOwner/$repoName/releases?per_page=1',
        );
        final listResp = await http
            .get(listUri, headers: headers)
            .timeout(const Duration(seconds: 12));
        if (listResp.statusCode == 200) {
          final decoded = json.decode(listResp.body);
          if (decoded is List && decoded.isNotEmpty) {
            releaseJson = decoded.first as Map<String, dynamic>;
          }
        }
      }

      if (releaseJson == null) {
        _availableUpdate = null;
        return null;
      }

      final tagName = (releaseJson['tag_name'] as String?) ?? '';
      final releaseName = (releaseJson['name'] as String?) ?? tagName;
      final releaseNotes = (releaseJson['body'] as String?)?.trim() ?? '';
      final releasePageUrl = (releaseJson['html_url'] as String?) ??
          'https://github.com/$repoOwner/$repoName/releases';

      // Extrai versão da tag (ex: v1.0.1) ou do nome da release (ex: DaPlayer v1.0.1)
      final latestVersion =
          _extractSemver(tagName) ?? _extractSemver(releaseName);
      if (latestVersion == null || !isNewerVersion(latestVersion, currentVersion)) {
        _availableUpdate = null;
        return null;
      }

      final assets = (releaseJson['assets'] as List<dynamic>? ?? [])
          .whereType<Map<String, dynamic>>()
          .toList();
      final selectedAsset = _pickPlatformAsset(assets);

      final info = AppUpdateInfo(
        currentVersion: currentVersion,
        latestVersion: latestVersion,
        tagName: tagName,
        releaseName: releaseName.isNotEmpty ? releaseName : 'DaPlayer v$latestVersion',
        releaseNotes: releaseNotes.isNotEmpty
            ? releaseNotes
            : 'Melhorias de desempenho, estabilidade e novos recursos.',
        releasePageUrl: releasePageUrl,
        downloadUrl: selectedAsset?['browser_download_url'] as String?,
        assetName: selectedAsset?['name'] as String?,
        assetSizeBytes: (selectedAsset?['size'] as int?) ?? 0,
      );

      _availableUpdate = info;
      return info;
    } catch (e) {
      debugPrint('Erro ao verificar atualizações no GitHub Releases: $e');
      return null;
    } finally {
      _isChecking = false;
      notifyListeners();
    }
  }

  /// Escolhe o arquivo instalador adequado para o sistema operacional atual
  Map<String, dynamic>? _pickPlatformAsset(List<Map<String, dynamic>> assets) {
    if (assets.isEmpty) return null;

    if (Platform.isAndroid) {
      final apks = assets.where((a) {
        final name = (a['name'] as String? ?? '').toLowerCase();
        return name.endsWith('.apk');
      }).toList();
      if (apks.isEmpty) return null;
      final primary = apks.where(
        (a) => (a['name'] as String? ?? '').toLowerCase() == 'daplayer.apk',
      );
      return primary.isNotEmpty ? primary.first : apks.first;
    }

    if (Platform.isWindows) {
      final exes = assets.where((a) {
        final name = (a['name'] as String? ?? '').toLowerCase();
        return name.endsWith('.exe');
      }).toList();
      if (exes.isEmpty) return null;
      final setup = exes.where((a) {
        final name = (a['name'] as String? ?? '').toLowerCase();
        return name.contains('setup') || name.contains('installer');
      });
      return setup.isNotEmpty ? setup.first : exes.first;
    }

    if (Platform.isLinux) {
      final isAppImage = (Platform.environment['APPIMAGE'] ?? '').isNotEmpty;
      if (isAppImage) {
        final appImages = assets.where((a) {
          final name = (a['name'] as String? ?? '').toLowerCase();
          return name.endsWith('.appimage');
        }).toList();
        if (appImages.isNotEmpty) return appImages.first;
      }

      // Caso não esteja rodando via AppImage, prioriza .AppImage, .deb ou .rpm
      for (final ext in ['.appimage', '.deb', '.rpm', '.tar.gz']) {
        final match = assets.where((a) {
          final name = (a['name'] as String? ?? '').toLowerCase();
          return name.endsWith(ext);
        });
        if (match.isNotEmpty) return match.first;
      }
    }

    return null;
  }

  /// Baixa o instalador da atualização com callback de progresso real (0.0 a 1.0)
  Future<File?> downloadUpdate(
    AppUpdateInfo info, {
    void Function(double progress, int receivedBytes, int totalBytes)? onProgress,
  }) async {
    if (!info.hasDirectDownload) return null;

    final tempDir = await getTemporaryDirectory();
    final updateDir = Directory(p.join(tempDir.path, 'daplayer_updates'));
    if (!await updateDir.exists()) {
      await updateDir.create(recursive: true);
    }

    final fileName = info.assetName ??
        (Platform.isAndroid
            ? 'DaPlayer-${info.latestVersion}.apk'
            : Platform.isWindows
                ? 'DaPlayer-Setup-${info.latestVersion}.exe'
                : 'DaPlayer-${info.latestVersion}.AppImage');

    final destFile = File(p.join(updateDir.path, fileName));
    final partFile = File('${destFile.path}.part');

    HttpClient? client;
    IOSink? sink;
    try {
      if (await partFile.exists()) await partFile.delete();

      client = HttpClient()..connectionTimeout = const Duration(seconds: 20);
      final req = await client.getUrl(Uri.parse(info.downloadUrl!));
      req.headers.set(HttpHeaders.userAgentHeader, 'DaPlayer/${info.currentVersion}');
      final resp = await req.close();

      if (resp.statusCode != HttpStatus.ok) {
        throw Exception('HTTP ${resp.statusCode} ao baixar atualização');
      }

      final totalBytes = resp.contentLength > 0
          ? resp.contentLength
          : info.assetSizeBytes;
      sink = partFile.openWrite();

      int received = 0;
      await for (final chunk in resp) {
        sink.add(chunk);
        received += chunk.length;
        final progress = totalBytes > 0
            ? (received / totalBytes).clamp(0.0, 1.0)
            : 0.0;
        onProgress?.call(progress, received, totalBytes);
      }

      await sink.flush();
      await sink.close();
      sink = null;

      if (await destFile.exists()) await destFile.delete();
      await partFile.rename(destFile.path);
      onProgress?.call(1.0, received, totalBytes > 0 ? totalBytes : received);
      return destFile;
    } catch (e) {
      debugPrint('Erro ao baixar atualização: $e');
      try {
        await sink?.close();
      } catch (_) {}
      try {
        if (await partFile.exists()) await partFile.delete();
      } catch (_) {}
      return null;
    } finally {
      client?.close(force: true);
    }
  }

  /// Instala o arquivo baixado conforme o sistema operacional (Android, Windows ou Linux)
  Future<UpdateInstallResult> installDownloadedUpdate(
    File downloadedFile,
    AppUpdateInfo info,
  ) async {
    try {
      if (Platform.isAndroid) {
        final status = await _updaterChannel.invokeMethod<String>(
          'installApk',
          {'filePath': downloadedFile.path},
        );

        if (status == 'needs_permission') {
          return UpdateInstallResult(
            status: UpdateInstallStatus.needsPermission,
            message:
                'Autorize "Instalar apps desconhecidos" para o DaPlayer nas configurações do Android e depois toque em "Instalar Agora".',
            downloadedFilePath: downloadedFile.path,
          );
        }

        return UpdateInstallResult(
          status: UpdateInstallStatus.started,
          message: 'Instalador do Android aberto! Toque em "Atualizar" para concluir.',
          downloadedFilePath: downloadedFile.path,
        );
      }

      if (Platform.isWindows) {
        // Inno Setup fecha o DaPlayer, atualiza os arquivos silenciosamente e reabre o app
        await Process.start(
          downloadedFile.path,
          ['/SILENT', '/CLOSEAPPLICATIONS', '/RESTARTAPPLICATIONS'],
          mode: ProcessStartMode.detached,
        );
        Future.delayed(const Duration(milliseconds: 500), () => exit(0));
        return UpdateInstallResult(
          status: UpdateInstallStatus.started,
          message: 'Instalando atualização do DaPlayer no Windows...',
          downloadedFilePath: downloadedFile.path,
        );
      }

      if (Platform.isLinux) {
        final currentAppImage = Platform.environment['APPIMAGE'];
        if (currentAppImage != null &&
            currentAppImage.isNotEmpty &&
            downloadedFile.path.toLowerCase().endsWith('.appimage')) {
          // Auto-atualização transparente do AppImage: substitui o arquivo atual e reinicia
          await Process.run('chmod', ['+x', downloadedFile.path]);
          final targetFile = File(currentAppImage);
          final backupPath = '$currentAppImage.old';
          try {
            if (await File(backupPath).exists()) {
              await File(backupPath).delete();
            }
            await targetFile.rename(backupPath);
            await downloadedFile.copy(currentAppImage);
            await Process.run('chmod', ['+x', currentAppImage]);
            await Process.start(
              currentAppImage,
              [],
              mode: ProcessStartMode.detached,
            );
            Future.delayed(const Duration(milliseconds: 400), () => exit(0));
            return UpdateInstallResult(
              status: UpdateInstallStatus.started,
              message: 'AppImage atualizado! Reiniciando o DaPlayer...',
              downloadedFilePath: currentAppImage,
            );
          } catch (e) {
            debugPrint('Aviso ao substituir AppImage diretamente: $e');
          }
        }

        // Para .deb/.rpm ou fallback no Linux, salva em ~/Downloads e abre o arquivo/pasta
        final home = Platform.environment['HOME'] ?? '';
        final downloadsDir = Directory(p.join(home, 'Downloads'));
        String finalPath = downloadedFile.path;
        if (home.isNotEmpty && await downloadsDir.exists()) {
          final dest = p.join(downloadsDir.path, p.basename(downloadedFile.path));
          await downloadedFile.copy(dest);
          finalPath = dest;
          if (finalPath.toLowerCase().endsWith('.appimage')) {
            await Process.run('chmod', ['+x', finalPath]);
          }
        }
        await Process.start('xdg-open', [p.dirname(finalPath)], mode: ProcessStartMode.detached);
        return UpdateInstallResult(
          status: UpdateInstallStatus.downloadedToFolder,
          message: 'Nova versão salva em: $finalPath',
          downloadedFilePath: finalPath,
        );
      }

      // Fallback genérico: abre a página da Release no navegador
      await openReleasePage(info);
      return const UpdateInstallResult(
        status: UpdateInstallStatus.openedReleasePage,
        message: 'Página da nova versão aberta no navegador.',
      );
    } catch (e) {
      debugPrint('Erro ao instalar atualização: $e');
      return UpdateInstallResult(
        status: UpdateInstallStatus.failed,
        message: 'Não foi possível iniciar a instalação automática: $e',
        downloadedFilePath: downloadedFile.path,
      );
    }
  }

  Future<void> openReleasePage(AppUpdateInfo info) async {
    final uri = Uri.parse(info.releasePageUrl);
    await launchUrl(uri, mode: LaunchMode.externalApplication);
  }
}
