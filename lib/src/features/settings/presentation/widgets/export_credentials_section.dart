import 'package:kafkalyzer/l10n/app_localizations.dart';
import 'package:material_ui/material_ui.dart';

/// Reusable credentials opt-in and passphrase entry section shared by
/// `ExportCredentialsDialog` and `ExportConfigurationDialog`.
class ExportCredentialsSection extends StatefulWidget {
  static const int minPassphraseLength = 12;

  final AppLocalizations l10n;
  final bool enabled;
  final String? disabledHint;
  final bool includeCredentials;
  final ValueChanged<bool> onIncludeCredentialsChanged;
  final TextEditingController passphraseController;
  final TextEditingController confirmController;
  final VoidCallback onPassphraseChanged;

  const ExportCredentialsSection({
    super.key,
    required this.l10n,
    required this.includeCredentials,
    required this.onIncludeCredentialsChanged,
    required this.passphraseController,
    required this.confirmController,
    required this.onPassphraseChanged,
    this.enabled = true,
    this.disabledHint,
  });

  /// Returns `true` when credentials are excluded or when both passphrase
  /// fields meet the minimum length and match identically.
  static bool isValid({
    required bool includeCredentials,
    required String passphrase,
    required String confirm,
  }) {
    if (!includeCredentials) return true;
    return passphrase.runes.length >= minPassphraseLength &&
        passphrase == confirm;
  }

  @override
  State<ExportCredentialsSection> createState() =>
      _ExportCredentialsSectionState();
}

class _ExportCredentialsSectionState extends State<ExportCredentialsSection> {
  bool _obscurePassphrase = true;
  bool _obscureConfirm = true;

  @override
  Widget build(BuildContext context) {
    final l10n = widget.l10n;
    final passphrase = widget.passphraseController.text;
    final confirm = widget.confirmController.text;
    final tooShort =
        passphrase.runes.length < ExportCredentialsSection.minPassphraseLength;
    final mismatch = confirm.isNotEmpty && passphrase != confirm;
    final active = widget.enabled && widget.includeCredentials;

    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        CheckboxListTile(
          key: const Key('export_include_credentials_checkbox'),
          contentPadding: EdgeInsets.zero,
          title: Text(l10n.includeCredentialsInExport),
          subtitle: !widget.enabled && widget.disabledHint != null
              ? Text(widget.disabledHint!)
              : null,
          value: active,
          onChanged: widget.enabled
              ? (val) => widget.onIncludeCredentialsChanged(val ?? false)
              : null,
        ),
        if (active) ...[
          const SizedBox(height: 12),
          TextField(
            controller: widget.passphraseController,
            obscureText: _obscurePassphrase,
            enableSuggestions: false,
            autocorrect: false,
            autofillHints: null,
            onChanged: (_) => widget.onPassphraseChanged(),
            decoration: InputDecoration(
              labelText: l10n.exportPassphraseLabel,
              errorText: passphrase.isNotEmpty && tooShort
                  ? l10n.exportPassphraseTooShort(
                      ExportCredentialsSection.minPassphraseLength,
                    )
                  : null,
              border: const OutlineInputBorder(),
              suffixIcon: IconButton(
                icon: Icon(
                  _obscurePassphrase ? Icons.visibility : Icons.visibility_off,
                ),
                tooltip: _obscurePassphrase
                    ? l10n.showPassphrase
                    : l10n.hidePassphrase,
                onPressed: () {
                  setState(() {
                    _obscurePassphrase = !_obscurePassphrase;
                  });
                },
              ),
            ),
          ),
          const SizedBox(height: 12),
          TextField(
            controller: widget.confirmController,
            obscureText: _obscureConfirm,
            enableSuggestions: false,
            autocorrect: false,
            autofillHints: null,
            onChanged: (_) => widget.onPassphraseChanged(),
            decoration: InputDecoration(
              labelText: l10n.exportPassphraseConfirmLabel,
              errorText: mismatch ? l10n.exportPassphraseMismatch : null,
              border: const OutlineInputBorder(),
              suffixIcon: IconButton(
                icon: Icon(
                  _obscureConfirm ? Icons.visibility : Icons.visibility_off,
                ),
                tooltip: _obscureConfirm
                    ? l10n.showPassphrase
                    : l10n.hidePassphrase,
                onPressed: () {
                  setState(() {
                    _obscureConfirm = !_obscureConfirm;
                  });
                },
              ),
            ),
          ),
          const SizedBox(height: 12),
          Container(
            padding: const EdgeInsets.all(12),
            decoration: BoxDecoration(
              color: Theme.of(
                context,
              ).colorScheme.errorContainer.withValues(alpha: 0.3),
              borderRadius: BorderRadius.circular(8),
              border: Border.all(
                color: Theme.of(
                  context,
                ).colorScheme.error.withValues(alpha: 0.5),
              ),
            ),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Icon(
                  Icons.warning_amber_rounded,
                  color: Theme.of(context).colorScheme.error,
                  size: 20,
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        l10n.includeCredentialsWarning,
                        style: Theme.of(context).textTheme.bodySmall?.copyWith(
                          color: Theme.of(context).colorScheme.error,
                        ),
                      ),
                      const SizedBox(height: 6),
                      Text(
                        l10n.exportPassphraseNotRecoverable,
                        style: Theme.of(context).textTheme.bodySmall?.copyWith(
                          color: Theme.of(context).colorScheme.error,
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ],
      ],
    );
  }
}
