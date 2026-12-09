import 'package:kafkalyzer/l10n/app_localizations.dart';
import 'package:kafkalyzer/src/features/settings/presentation/widgets/export_credentials_section.dart';
import 'package:material_ui/material_ui.dart';

class ExportCredentialsChoice {
  final String? passphrase;
  const ExportCredentialsChoice({this.passphrase});
}

class ExportCredentialsDialog extends StatefulWidget {
  final String title;
  final AppLocalizations l10n;

  const ExportCredentialsDialog({
    super.key,
    required this.title,
    required this.l10n,
  });

  @override
  State<ExportCredentialsDialog> createState() =>
      ExportCredentialsDialogState();
}

class ExportCredentialsDialogState extends State<ExportCredentialsDialog> {
  bool _includeCredentials = false;
  final _passphraseController = TextEditingController();
  final _confirmController = TextEditingController();

  @override
  void dispose() {
    _passphraseController.dispose();
    _confirmController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final l10n = widget.l10n;
    final canExport = ExportCredentialsSection.isValid(
      includeCredentials: _includeCredentials,
      passphrase: _passphraseController.text,
      confirm: _confirmController.text,
    );

    return AlertDialog(
      title: Text(widget.title),
      content: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 480),
        child: SingleChildScrollView(
          child: ExportCredentialsSection(
            l10n: l10n,
            includeCredentials: _includeCredentials,
            onIncludeCredentialsChanged: (val) {
              setState(() {
                _includeCredentials = val;
              });
            },
            passphraseController: _passphraseController,
            confirmController: _confirmController,
            onPassphraseChanged: () => setState(() {}),
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(null),
          child: Text(l10n.cancel),
        ),
        FilledButton(
          onPressed: canExport
              ? () => Navigator.of(context).pop(
                  ExportCredentialsChoice(
                    passphrase: _includeCredentials
                        ? _passphraseController.text
                        : null,
                  ),
                )
              : null,
          child: Text(l10n.export),
        ),
      ],
    );
  }
}
