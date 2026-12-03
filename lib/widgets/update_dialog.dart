import 'dart:io';
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import '../providers/theme_provider.dart';
import '../services/update_service.dart';

class UpdateDialog extends StatefulWidget {
  final AppUpdateInfo updateInfo;

  const UpdateDialog({super.key, required this.updateInfo});

  @override
  State<UpdateDialog> createState() => _UpdateDialogState();
}

class _UpdateDialogState extends State<UpdateDialog> {
  bool _isDownloading = false;
  double _progress = 0.0;
  int _receivedBytes = 0;
  int _totalBytes = 0;
  File? _downloadedFile;
  String? _statusMessage;
  bool _isError = false;

  String _formatBytes(int bytes) {
    if (bytes <= 0) return '';
    final mb = bytes / (1024 * 1024);
    return '${mb.toStringAsFixed(1)} MB';
  }

  Future<void> _startDownloadAndInstall() async {
    final info = widget.updateInfo;

    // Se já baixou (ex: voltou da tela de permissão do Android), apenas dispara a instalação novamente
    if (_downloadedFile != null && await _downloadedFile!.exists()) {
      await _installFile(_downloadedFile!);
      return;
    }

    if (!info.hasDirectDownload) {
      await UpdateService.instance.openReleasePage(info);
      if (mounted) Navigator.of(context).pop();
      return;
    }

    setState(() {
      _isDownloading = true;
      _isError = false;
      _progress = 0.0;
      _receivedBytes = 0;
      _totalBytes = info.assetSizeBytes;
      _statusMessage = 'Baixando DaPlayer v${info.latestVersion}...';
    });

    final file = await UpdateService.instance.downloadUpdate(
      info,
      onProgress: (progress, received, total) {
        if (!mounted) return;
        setState(() {
          _progress = progress;
          _receivedBytes = received;
          _totalBytes = total;
        });
      },
    );

    if (!mounted) return;

    if (file == null) {
      setState(() {
        _isDownloading = false;
        _isError = true;
        _statusMessage =
            'Falha ao baixar a atualização. Verifique sua internet ou baixe pelo GitHub.';
      });
      return;
    }

    setState(() {
      _downloadedFile = file;
      _isDownloading = false;
      _progress = 1.0;
      _statusMessage = 'Download concluído! Iniciando instalador...';
    });

    await _installFile(file);
  }

  Future<void> _installFile(File file) async {
    final result = await UpdateService.instance.installDownloadedUpdate(
      file,
      widget.updateInfo,
    );
    if (result.status == UpdateInstallStatus.started) {
      await UpdateService.instance.markUpdateInstallStarted(widget.updateInfo.tagName);
    }
    if (!mounted) return;

    setState(() {
      _statusMessage = result.message;
      _isError = result.status == UpdateInstallStatus.failed;
    });
  }

  @override
  Widget build(BuildContext context) {
    final palette = Provider.of<ThemeProvider>(context).current;
    final info = widget.updateInfo;
    final hasFileReady = _downloadedFile != null;

    return AlertDialog(
      backgroundColor: palette.cardBg,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(18)),
      title: Row(
        children: [
          Container(
            padding: const EdgeInsets.all(8),
            decoration: BoxDecoration(
              gradient: LinearGradient(
                colors: [palette.primary, palette.gradientEnd],
              ),
              borderRadius: BorderRadius.circular(10),
            ),
            child: const Icon(Icons.system_update, color: Colors.white, size: 22),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Text(
                  'Nova Atualização Disponível',
                  style: TextStyle(
                    color: Colors.white,
                    fontSize: 16,
                    fontWeight: FontWeight.bold,
                  ),
                ),
                Text(
                  'v${info.currentVersion}  →  v${info.latestVersion}',
                  style: TextStyle(
                    color: palette.accent,
                    fontSize: 12,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
      content: SizedBox(
        width: 420,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Container(
                padding: const EdgeInsets.all(12),
                decoration: BoxDecoration(
                  color: palette.tileBg,
                  borderRadius: BorderRadius.circular(12),
                  border: Border.all(color: Colors.white10),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const Text(
                      'Novidades desta versão:',
                      style: TextStyle(
                        color: Colors.white70,
                        fontSize: 12,
                        fontWeight: FontWeight.bold,
                      ),
                    ),
                    const SizedBox(height: 6),
                    Text(
                      info.releaseNotes,
                      style: const TextStyle(color: Colors.white60, fontSize: 12, height: 1.4),
                    ),
                    if (info.assetName != null) ...[
                      const SizedBox(height: 10),
                      Row(
                        children: [
                          Icon(Icons.inventory_2_outlined, color: palette.primaryLight, size: 15),
                          const SizedBox(width: 6),
                          Expanded(
                            child: Text(
                              info.assetSizeBytes > 0
                                  ? '${info.assetName} (${_formatBytes(info.assetSizeBytes)})'
                                  : info.assetName!,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(color: palette.primaryLight, fontSize: 11),
                            ),
                          ),
                        ],
                      ),
                    ],
                  ],
                ),
              ),
              if (_isDownloading || _progress > 0) ...[
                const SizedBox(height: 16),
                ClipRRect(
                  borderRadius: BorderRadius.circular(6),
                  child: LinearProgressIndicator(
                    value: _progress > 0 ? _progress : null,
                    minHeight: 8,
                    backgroundColor: Colors.white12,
                    valueColor: AlwaysStoppedAnimation<Color>(palette.accent),
                  ),
                ),
                const SizedBox(height: 6),
                Row(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: [
                    Text(
                      '${(_progress * 100).round()}%',
                      style: TextStyle(
                        color: palette.accent,
                        fontSize: 12,
                        fontWeight: FontWeight.bold,
                      ),
                    ),
                    if (_totalBytes > 0)
                      Text(
                        '${_formatBytes(_receivedBytes)} / ${_formatBytes(_totalBytes)}',
                        style: const TextStyle(color: Colors.white54, fontSize: 11),
                      ),
                  ],
                ),
              ],
              if (_statusMessage != null) ...[
                const SizedBox(height: 12),
                Text(
                  _statusMessage!,
                  style: TextStyle(
                    color: _isError ? Colors.redAccent : Colors.white70,
                    fontSize: 12,
                  ),
                ),
              ],
            ],
          ),
        ),
      ),
      actions: [
        if (!_isDownloading)
          TextButton(
            onPressed: () async {
              await UpdateService.instance.dismissUpdate(info.tagName);
              if (context.mounted) Navigator.of(context).pop();
            },
            child: const Text('Depois', style: TextStyle(color: Colors.white54)),
          ),
        if (_isError)
          OutlinedButton(
            style: OutlinedButton.styleFrom(
              foregroundColor: palette.accent,
              side: BorderSide(color: palette.accent),
            ),
            onPressed: () => UpdateService.instance.openReleasePage(info),
            child: const Text('Abrir GitHub'),
          ),
        ElevatedButton.icon(
          style: ElevatedButton.styleFrom(
            backgroundColor: palette.primary,
            shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
          ),
          onPressed: _isDownloading ? null : _startDownloadAndInstall,
          icon: _isDownloading
              ? const SizedBox(
                  width: 16,
                  height: 16,
                  child: CircularProgressIndicator(strokeWidth: 2, color: Colors.white),
                )
              : Icon(
                  hasFileReady ? Icons.install_mobile : Icons.download,
                  color: Colors.white,
                  size: 18,
                ),
          label: Text(
            _isDownloading
                ? 'Baixando...'
                : hasFileReady
                    ? 'Instalar Agora'
                    : info.hasDirectDownload
                        ? 'Atualizar Agora'
                        : 'Baixar no GitHub',
            style: const TextStyle(color: Colors.white, fontWeight: FontWeight.bold),
          ),
        ),
      ],
    );
  }
}
