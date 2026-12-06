import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:http/http.dart' as http;
import 'package:mobile_scanner/mobile_scanner.dart';

import '../../core/config.dart';
import '../../data/bridge_client.dart';
import '../../domain/models.dart';
import '../../shared/apple_motion.dart';
import '../../shared/apple_theme.dart';
import '../../state/providers.dart';

/// Pairing screen supporting v1/v2 QR scanning (`antigravity-rc://pair?...`),
/// iOS 16 inset grouped manual host/port/token entry, TLS toggle, and `/health`
/// connection probing.
class PairingScreen extends ConsumerStatefulWidget {
  const PairingScreen({
    super.key,
    this.httpClient,
  });

  /// Optional HTTP client for `/health` checks and `v2` pairing code exchange.
  final http.Client? httpClient;

  @override
  ConsumerState<PairingScreen> createState() => PairingScreenState();
}

class PairingScreenState extends ConsumerState<PairingScreen> {
  final GlobalKey<FormState> _formKey = GlobalKey<FormState>();
  final TextEditingController _hostController = TextEditingController();
  final TextEditingController _portController =
      TextEditingController(text: AppConfig.defaultPort.toString());
  final TextEditingController _tokenController = TextEditingController();

  MobileScannerController? _scannerController;
  bool _scannerActive = false;
  bool _isSaving = false;
  bool _isTestingHealth = false;
  bool _useTls = false;
  bool _tlsManuallyOverridden = false;
  String? _qrError;
  String? _submitError;
  String? _healthStatus;
  String? _healthError;

  @override
  void dispose() {
    _hostController.dispose();
    _portController.dispose();
    _tokenController.dispose();
    unawaited(_scannerController?.dispose());
    super.dispose();
  }

  static bool _shouldAutoEnableTls(String rawHost, String rawPort) {
    final normalizedHost =
        rawHost.trim().toLowerCase().replaceFirst(RegExp(r'\.$'), '');
    if (normalizedHost.endsWith('.ts.net') &&
        normalizedHost.length > '.ts.net'.length) {
      return true;
    }
    return rawPort.trim() == '443';
  }

  void _maybeAutoToggleTls() {
    if (_tlsManuallyOverridden) {
      return;
    }
    final suggested = _shouldAutoEnableTls(
      _hostController.text,
      _portController.text,
    );
    if (suggested != _useTls) {
      setState(() {
        _useTls = suggested;
      });
    }
  }

  void _onTlsChanged(bool value) {
    setState(() {
      _useTls = value;
      _tlsManuallyOverridden = true;
    });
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
      await handlePairingUri(raw);
      return;
    }
  }

  static String _extractErrorMessage(Object error) {
    if (error is FormatException) {
      return error.message;
    }
    if (error is LocalNetworkException) {
      return error.message;
    }
    if (error is BridgeApiException) {
      return error.message;
    }
    return error.toString();
  }

  /// Processes a scanned `v1` or `v2` `antigravity-rc://pair?...` URI.
  @visibleForTesting
  Future<void> handlePairingUri(String raw) async {
    setState(() {
      _isSaving = true;
      _submitError = null;
      _qrError = null;
    });
    try {
      await ref.read(pairingConfigProvider.notifier).pairFromUri(
            raw,
            httpClient: widget.httpClient,
          );
    } catch (e) {
      if (mounted) {
        setState(() => _qrError = _extractErrorMessage(e));
      }
    } finally {
      if (mounted) {
        setState(() => _isSaving = false);
      }
    }
  }

  Future<void> _testConnection() async {
    if (_isTestingHealth || _isSaving) {
      return;
    }
    final host = _hostController.text.trim();
    final port = int.tryParse(_portController.text.trim());
    if (host.isEmpty) {
      setState(() {
        _healthStatus = null;
        _healthError = 'Enter a bridge host or IP address before testing.';
      });
      return;
    }
    if (port == null || port < 1 || port > 65535) {
      setState(() {
        _healthStatus = null;
        _healthError = 'Port must be between 1 and 65535.';
      });
      return;
    }

    setState(() {
      _isTestingHealth = true;
      _healthStatus = null;
      _healthError = null;
    });

    final client = BridgeRestClient(
      config: PairingConfig(
        host: host,
        port: port,
        token: 'health-check',
        useTls: _useTls,
      ),
      httpClient: widget.httpClient,
    );

    try {
      final data = await client.health();
      final version = (data['version'] as String?)?.trim();
      final epoch = (data['epoch'] as String?)?.trim();
      final versionPart =
          (version != null && version.isNotEmpty) ? 'v$version' : 'ok';
      final epochPart =
          (epoch != null && epoch.isNotEmpty) ? ', epoch $epoch' : '';
      if (mounted) {
        setState(() {
          _healthStatus = 'Connected — $versionPart$epochPart';
          _healthError = null;
        });
      }
    } catch (e) {
      if (mounted) {
        setState(() {
          _healthStatus = null;
          _healthError = _extractErrorMessage(e);
        });
      }
    } finally {
      client.close();
      if (mounted) {
        setState(() => _isTestingHealth = false);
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
      PairingConfig(
        host: host,
        port: port,
        token: token,
        useTls: _useTls,
      ),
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
        setState(() => _submitError = e.toString());
      }
    } finally {
      if (mounted) {
        setState(() => _isSaving = false);
      }
    }
  }

  Widget _buildSectionHeader(String title, Color secondaryLabelColor) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(4, 0, 4, 8),
      child: Text(
        title,
        style: TextStyle(
          fontSize: 13,
          fontWeight: FontWeight.w500,
          letterSpacing: 0.5,
          color: secondaryLabelColor,
        ),
      ),
    );
  }

  Widget _buildGroupedContainer({
    required Color cardColor,
    required List<Widget> children,
  }) {
    return Container(
      decoration: BoxDecoration(
        color: cardColor,
        borderRadius: BorderRadius.circular(10),
      ),
      child: ClipRRect(
        borderRadius: BorderRadius.circular(10),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: children,
        ),
      ),
    );
  }

  InputDecoration _groupedFieldDecoration({
    required String labelText,
    String? hintText,
    required Color secondaryLabelColor,
    required Color tertiaryLabelColor,
    required Color redColor,
  }) {
    return InputDecoration(
      labelText: labelText,
      hintText: hintText,
      labelStyle: TextStyle(color: secondaryLabelColor),
      hintStyle: TextStyle(color: tertiaryLabelColor),
      errorStyle: TextStyle(color: redColor),
      border: InputBorder.none,
      contentPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
    );
  }

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final bgColor = isDark
        ? AppleDarkColors.systemBackground
        : AppleLightColors.systemBackground;
    final cardColor = isDark
        ? AppleDarkColors.secondarySystemBackground
        : AppleLightColors.secondarySystemBackground;
    final scannerBgColor = isDark
        ? AppleDarkColors.tertiarySystemBackground
        : AppleLightColors.tertiarySystemBackground;
    final separatorColor =
        isDark ? AppleDarkColors.separator : AppleLightColors.separator;
    final labelColor =
        isDark ? AppleDarkColors.label : AppleLightColors.label;
    final secondaryLabelColor = isDark
        ? AppleDarkColors.secondaryLabel
        : AppleLightColors.secondaryLabel;
    final tertiaryLabelColor = isDark
        ? AppleDarkColors.tertiaryLabel
        : AppleLightColors.tertiaryLabel;
    final accentColor =
        isDark ? AppleDarkColors.accent : AppleLightColors.accent;
    final onAccentColor =
        isDark ? AppleDarkColors.onAccent : AppleLightColors.onAccent;
    final greenColor =
        isDark ? AppleDarkColors.systemGreen : AppleLightColors.systemGreen;
    final redColor =
        isDark ? AppleDarkColors.systemRed : AppleLightColors.systemRed;

    return Scaffold(
      backgroundColor: bgColor,
      body: SafeArea(
        child: Center(
          child: SingleChildScrollView(
            padding: const EdgeInsets.all(24),
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 480),
              child: Form(
                key: _formKey,
                autovalidateMode: AutovalidateMode.onUserInteraction,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Icon(
                      Icons.devices_rounded,
                      size: 44,
                      color: accentColor,
                    ),
                    const SizedBox(height: 12),
                    Text(
                      'Pair Antigravity Bridge',
                      textAlign: TextAlign.center,
                      style: AppleTypography.display(context, color: labelColor),
                    ),
                    const SizedBox(height: 8),
                    Text(
                      'Scan the QR code printed by the Windows bridge or enter the connection details manually.',
                      textAlign: TextAlign.center,
                      style: AppleTypography.body(
                        context,
                        color: secondaryLabelColor,
                      ),
                    ),
                    const SizedBox(height: 24),
                    ApplePressScale(
                      child: OutlinedButton.icon(
                        style: OutlinedButton.styleFrom(
                          backgroundColor: cardColor,
                          foregroundColor: accentColor,
                          side: BorderSide(color: separatorColor, width: 0.5),
                        ),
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
                      Container(
                        decoration: BoxDecoration(
                          color: cardColor,
                          borderRadius: BorderRadius.circular(18),
                          border: Border.all(
                            color: accentColor.withValues(alpha: 0.35),
                            width: 1.0,
                          ),
                        ),
                        child: ClipRRect(
                          borderRadius: BorderRadius.circular(17),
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
                                  color: scannerBgColor,
                                  padding: const EdgeInsets.all(16),
                                  alignment: Alignment.center,
                                  child: Column(
                                    mainAxisSize: MainAxisSize.min,
                                    children: [
                                      Icon(
                                        Icons.no_photography_outlined,
                                        color: redColor,
                                        size: 32,
                                      ),
                                      const SizedBox(height: 8),
                                      Text(
                                        message,
                                        textAlign: TextAlign.center,
                                        style: AppleTypography.caption(
                                          context,
                                          color: labelColor,
                                        ),
                                      ),
                                    ],
                                  ),
                                );
                              },
                            ),
                          ),
                        ),
                      ),
                    ],
                    if (_qrError != null) ...[
                      const SizedBox(height: 12),
                      _StatusBanner(
                        icon: Icons.error_outline_rounded,
                        message: _qrError!,
                        accentColor: redColor,
                        cardColor: cardColor,
                        textColor: labelColor,
                      ),
                    ],
                    const SizedBox(height: 24),
                    _buildSectionHeader('BRIDGE ADDRESS', secondaryLabelColor),
                    _buildGroupedContainer(
                      cardColor: cardColor,
                      children: [
                        TextFormField(
                          controller: _hostController,
                          enabled: !_isSaving,
                          keyboardType: TextInputType.url,
                          style: TextStyle(color: labelColor),
                          cursorColor: accentColor,
                          onChanged: (_) => _maybeAutoToggleTls(),
                          decoration: _groupedFieldDecoration(
                            labelText: 'Bridge Host / IP',
                            hintText: '192.168.1.50 or my-pc.tailnet.ts.net',
                            secondaryLabelColor: secondaryLabelColor,
                            tertiaryLabelColor: tertiaryLabelColor,
                            redColor: redColor,
                          ),
                          validator: (value) {
                            if (value == null || value.trim().isEmpty) {
                              return 'Enter the bridge host or IP address';
                            }
                            return null;
                          },
                        ),
                        Container(height: 0.5, color: separatorColor),
                        TextFormField(
                          controller: _portController,
                          enabled: !_isSaving,
                          keyboardType: TextInputType.number,
                          style: TextStyle(color: labelColor),
                          cursorColor: accentColor,
                          onChanged: (_) => _maybeAutoToggleTls(),
                          decoration: _groupedFieldDecoration(
                            labelText: 'Port',
                            hintText: '8787 or 443',
                            secondaryLabelColor: secondaryLabelColor,
                            tertiaryLabelColor: tertiaryLabelColor,
                            redColor: redColor,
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
                      ],
                    ),
                    const SizedBox(height: 20),
                    _buildSectionHeader(
                      'TRANSPORT & SECURITY',
                      secondaryLabelColor,
                    ),
                    _buildGroupedContainer(
                      cardColor: cardColor,
                      children: [
                        Padding(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 16,
                            vertical: 10,
                          ),
                          child: Row(
                            children: [
                              Expanded(
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    Text(
                                      'Use HTTPS / WSS (TLS)',
                                      style: AppleTypography.body(
                                        context,
                                        color: labelColor,
                                      ),
                                    ),
                                    const SizedBox(height: 2),
                                    Text(
                                      'Auto-enabled for *.ts.net and port 443',
                                      style: AppleTypography.caption(
                                        context,
                                        color: secondaryLabelColor,
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                              Switch.adaptive(
                                value: _useTls,
                                activeTrackColor: greenColor,
                                onChanged: _isSaving ? null : _onTlsChanged,
                              ),
                            ],
                          ),
                        ),
                        Container(height: 0.5, color: separatorColor),
                        TextFormField(
                          controller: _tokenController,
                          enabled: !_isSaving,
                          obscureText: true,
                          style: TextStyle(color: labelColor),
                          cursorColor: accentColor,
                          decoration: _groupedFieldDecoration(
                            labelText: 'Bearer Token',
                            secondaryLabelColor: secondaryLabelColor,
                            tertiaryLabelColor: tertiaryLabelColor,
                            redColor: redColor,
                          ),
                          validator: (value) {
                            if (value == null || value.trim().isEmpty) {
                              return 'Enter the bridge pairing token';
                            }
                            return null;
                          },
                        ),
                      ],
                    ),
                    if (_healthStatus != null) ...[
                      const SizedBox(height: 14),
                      _StatusBanner(
                        icon: Icons.check_circle_rounded,
                        message: _healthStatus!,
                        accentColor: greenColor,
                        cardColor: cardColor,
                        textColor: labelColor,
                      ),
                    ],
                    if (_healthError != null) ...[
                      const SizedBox(height: 14),
                      _StatusBanner(
                        icon: Icons.error_outline_rounded,
                        message: _healthError!,
                        accentColor: redColor,
                        cardColor: cardColor,
                        textColor: labelColor,
                      ),
                    ],
                    if (_submitError != null) ...[
                      const SizedBox(height: 14),
                      _StatusBanner(
                        icon: Icons.error_outline_rounded,
                        message: _submitError!,
                        accentColor: redColor,
                        cardColor: cardColor,
                        textColor: labelColor,
                      ),
                    ],
                    const SizedBox(height: 18),
                    ApplePressScale(
                      enabled: !_isSaving && !_isTestingHealth,
                      child: OutlinedButton(
                        style: OutlinedButton.styleFrom(
                          backgroundColor: cardColor,
                          foregroundColor: accentColor,
                          side: BorderSide(color: separatorColor, width: 0.5),
                        ),
                        onPressed:
                            (_isSaving || _isTestingHealth) ? null : _testConnection,
                        child: Text(
                          _isTestingHealth ? 'Testing…' : 'Test Connection',
                        ),
                      ),
                    ),
                    const SizedBox(height: 10),
                    ApplePressScale(
                      enabled: !_isSaving,
                      child: FilledButton(
                        style: FilledButton.styleFrom(
                          backgroundColor: accentColor,
                          foregroundColor: onAccentColor,
                        ),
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
          ),
        ),
      ),
    );
  }
}

class _StatusBanner extends StatelessWidget {
  const _StatusBanner({
    required this.icon,
    required this.message,
    required this.accentColor,
    required this.cardColor,
    required this.textColor,
  });

  final IconData icon;
  final String message;
  final Color accentColor;
  final Color cardColor;
  final Color textColor;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
      decoration: BoxDecoration(
        color: cardColor,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(
          color: accentColor.withValues(alpha: 0.45),
          width: 0.5,
        ),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(icon, size: 18, color: accentColor),
          const SizedBox(width: 10),
          Expanded(
            child: Text(
              message,
              style: AppleTypography.caption(context, color: textColor),
            ),
          ),
        ],
      ),
    );
  }
}
