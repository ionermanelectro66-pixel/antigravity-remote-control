import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:mobile_scanner/mobile_scanner.dart';

import '../../core/config.dart';
import '../../domain/models.dart';
import '../../shared/apple_motion.dart';
import '../../state/providers.dart';

/// Pairing screen supporting QR scanning (`antigravity-rc://pair?...`) with
/// camera-denied / unsupported-platform fallback and manual host/port/token
/// entry.
class PairingScreen extends ConsumerStatefulWidget {
  const PairingScreen({super.key});

  @override
  ConsumerState<PairingScreen> createState() => _PairingScreenState();
}

class _PairingScreenState extends ConsumerState<PairingScreen> {
  final GlobalKey<FormState> _formKey = GlobalKey<FormState>();
  final TextEditingController _hostController = TextEditingController();
  final TextEditingController _portController =
      TextEditingController(text: AppConfig.defaultPort.toString());
  final TextEditingController _tokenController = TextEditingController();

  MobileScannerController? _scannerController;
  bool _scannerActive = false;
  bool _isSaving = false;
  String? _qrError;
  String? _submitError;

  @override
  void dispose() {
    _hostController.dispose();
    _portController.dispose();
    _tokenController.dispose();
    unawaited(_scannerController?.dispose());
    super.dispose();
  }

  void _toggleScanner() {
    setState(() {
      _qrError = null;
      if (_scannerActive) {
        _scannerActive = false;
        unawaited(_scannerController?.dispose());
        _scannerController = null;
      } else {
        _scannerController = MobileScannerController();
        _scannerActive = true;
      }
    });
  }

  Future<void> _handleBarcode(BarcodeCapture capture) async {
    if (_isSaving) {
      return;
    }
    for (final barcode in capture.barcodes) {
      final raw = barcode.rawValue;
      if (raw == null || raw.trim().isEmpty) {
        continue;
      }
      try {
        final config = PairingConfig.fromPairingUri(raw);
        await _savePairing(config);
        return;
      } on FormatException catch (e) {
        if (mounted) {
          setState(() => _qrError = e.message);
        }
      }
    }
  }

  Future<void> _submitManual() async {
    if (_isSaving) {
      return;
    }
    if (!(_formKey.currentState?.validate() ?? false)) {
      return;
    }
    final host = _hostController.text.trim();
    final port = int.parse(_portController.text.trim());
    final token = _tokenController.text.trim();

    await _savePairing(
      PairingConfig(host: host, port: port, token: token),
    );
  }

  Future<void> _savePairing(PairingConfig config) async {
    setState(() {
      _isSaving = true;
      _submitError = null;
      _qrError = null;
    });
    try {
      await ref.read(pairingConfigProvider.notifier).pair(config);
    } catch (e) {
      if (mounted) {
        setState(() {
          _submitError = e.toString();
          _isSaving = false;
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;

    return Scaffold(
      body: SafeArea(
        child: Center(
          child: SingleChildScrollView(
            padding: const EdgeInsets.all(24),
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 480),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Icon(
                    Icons.devices_rounded,
                    size: 44,
                    color: colors.primary,
                  ),
                  const SizedBox(height: 12),
                  Text(
                    'Pair Antigravity Bridge',
                    textAlign: TextAlign.center,
                    style: AppleTypography.display(context),
                  ),
                  const SizedBox(height: 8),
                  Text(
                    'Scan the QR code printed by the Windows bridge or enter the connection details manually.',
                    textAlign: TextAlign.center,
                    style: AppleTypography.body(
                      context,
                      color: colors.onSurfaceVariant,
                    ),
                  ),
                  const SizedBox(height: 24),
                  ApplePressScale(
                    child: OutlinedButton.icon(
                      onPressed: _toggleScanner,
                      icon: Icon(
                        _scannerActive
                            ? Icons.close_rounded
                            : Icons.qr_code_scanner_rounded,
                      ),
                      label: Text(
                        _scannerActive ? 'Hide QR Scanner' : 'Scan QR Code',
                      ),
                    ),
                  ),
                  if (_scannerActive && _scannerController != null) ...[
                    const SizedBox(height: 14),
                    ClipRRect(
                      borderRadius: BorderRadius.circular(18),
                      child: SizedBox(
                        height: 240,
                        child: MobileScanner(
                          controller: _scannerController,
                          onDetect: _handleBarcode,
                          errorBuilder: (context, error) {
                            final String message = switch (error.errorCode) {
                              MobileScannerErrorCode.permissionDenied =>
                                'Camera access denied. Enable Camera in iPadOS Settings or use manual pairing below.',
                              MobileScannerErrorCode.unsupported =>
                                'Camera scanning is not supported on this device. Use manual pairing below.',
                              _ =>
                                'Camera error (${error.errorCode.name}). Use manual pairing below.',
                            };
                            return Container(
                              color: colors.surfaceContainerHighest,
                              padding: const EdgeInsets.all(16),
                              alignment: Alignment.center,
                              child: Column(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  Icon(
                                    Icons.no_photography_outlined,
                                    color: colors.error,
                                    size: 32,
                                  ),
                                  const SizedBox(height: 8),
                                  Text(
                                    message,
                                    textAlign: TextAlign.center,
                                    style: AppleTypography.caption(context),
                                  ),
                                ],
                              ),
                            );
                          },
                        ),
                      ),
                    ),
                  ],
                  if (_qrError != null) ...[
                    const SizedBox(height: 10),
                    Text(
                      _qrError!,
                      textAlign: TextAlign.center,
                      style: AppleTypography.caption(
                        context,
                        color: colors.error,
                      ),
                    ),
                  ],
                  const SizedBox(height: 24),
                  Container(
                    padding: const EdgeInsets.all(18),
                    decoration: BoxDecoration(
                      color: colors.surfaceContainerLow,
                      borderRadius: BorderRadius.circular(18),
                      border: Border.all(color: colors.outlineVariant),
                    ),
                    child: Form(
                      key: _formKey,
                      autovalidateMode: AutovalidateMode.onUserInteraction,
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          Text(
                            'Manual Connection',
                            style: AppleTypography.titleMedium(context),
                          ),
                          const SizedBox(height: 14),
                          TextFormField(
                            controller: _hostController,
                            enabled: !_isSaving,
                            keyboardType: TextInputType.url,
                            decoration: const InputDecoration(
                              labelText: 'Bridge Host / IP',
                              hintText: '192.168.1.50 or my-pc.tailnet.ts.net',
                              border: OutlineInputBorder(),
                            ),
                            validator: (value) {
                              if (value == null || value.trim().isEmpty) {
                                return 'Enter the bridge host or IP address';
                              }
                              return null;
                            },
                          ),
                          const SizedBox(height: 12),
                          TextFormField(
                            controller: _portController,
                            enabled: !_isSaving,
                            keyboardType: TextInputType.number,
                            decoration: const InputDecoration(
                              labelText: 'Port',
                              border: OutlineInputBorder(),
                            ),
                            validator: (value) {
                              final parsed = int.tryParse(value?.trim() ?? '');
                              if (parsed == null ||
                                  parsed < 1 ||
                                  parsed > 65535) {
                                return 'Port must be between 1 and 65535';
                              }
                              return null;
                            },
                          ),
                          const SizedBox(height: 12),
                          TextFormField(
                            controller: _tokenController,
                            enabled: !_isSaving,
                            obscureText: true,
                            decoration: const InputDecoration(
                              labelText: 'Bearer Token',
                              border: OutlineInputBorder(),
                            ),
                            validator: (value) {
                              if (value == null || value.trim().isEmpty) {
                                return 'Enter the bridge pairing token';
                              }
                              return null;
                            },
                          ),
                          if (_submitError != null) ...[
                            const SizedBox(height: 10),
                            Text(
                              _submitError!,
                              style: AppleTypography.caption(
                                context,
                                color: colors.error,
                              ),
                            ),
                          ],
                          const SizedBox(height: 16),
                          ApplePressScale(
                            enabled: !_isSaving,
                            child: FilledButton(
                              onPressed: _isSaving ? null : _submitManual,
                              child: Text(
                                _isSaving ? 'Connecting…' : 'Connect to Bridge',
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}
