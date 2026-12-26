import 'package:material_ui/material_ui.dart';

/// One line of advice with an icon and an optional action.
class ComparisonNotice extends StatelessWidget {
  final String text;
  final bool isWarning;
  final String? actionLabel;
  final VoidCallback? onAction;

  const ComparisonNotice({
    super.key,
    required this.text,
    this.isWarning = true,
    this.actionLabel,
    this.onAction,
  });

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 4),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(
            isWarning ? Icons.warning_amber : Icons.info_outline,
            size: 18,
            color: isWarning ? colors.error : colors.onSurfaceVariant,
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(text),
                if (actionLabel != null)
                  TextButton(onPressed: onAction, child: Text(actionLabel!)),
              ],
            ),
          ),
        ],
      ),
    );
  }
}
