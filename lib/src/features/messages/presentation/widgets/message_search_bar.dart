import 'dart:async';
import 'package:material_ui/material_ui.dart';
import 'package:kafkalyzer/l10n/app_localizations.dart';

class MessageSearchBar extends StatefulWidget {
  final String searchPhrase;
  final ValueChanged<String> onSearchChanged;
  final int matchCount;
  final int totalCount;
  final bool showNonMatches;
  final ValueChanged<bool> onShowNonMatchesChanged;

  const MessageSearchBar({
    super.key,
    required this.searchPhrase,
    required this.onSearchChanged,
    required this.matchCount,
    this.totalCount = 0,
    required this.showNonMatches,
    required this.onShowNonMatchesChanged,
  });

  @override
  State<MessageSearchBar> createState() => _MessageSearchBarState();
}

class _MessageSearchBarState extends State<MessageSearchBar> {
  Timer? _debounce;
  late TextEditingController _controller;

  @override
  void initState() {
    super.initState();
    _controller = TextEditingController(text: widget.searchPhrase);
  }

  @override
  void didUpdateWidget(covariant MessageSearchBar oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.searchPhrase != oldWidget.searchPhrase) {
      if (_controller.text != widget.searchPhrase) {
        _controller.text = widget.searchPhrase;
        _controller.selection = TextSelection.collapsed(
          offset: widget.searchPhrase.length,
        );
      }
    }
  }

  @override
  void dispose() {
    final hadPendingDebounce = _debounce?.isActive ?? false;
    _debounce?.cancel();
    if (hadPendingDebounce && _controller.text != widget.searchPhrase) {
      widget.onSearchChanged(_controller.text);
    }
    _controller.dispose();
    super.dispose();
  }

  void _onTextChanged(String value) {
    if (_debounce?.isActive ?? false) _debounce!.cancel();
    _debounce = Timer(const Duration(milliseconds: 300), () {
      widget.onSearchChanged(value);
    });
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final countText = widget.searchPhrase.isNotEmpty
        ? (l10n != null && widget.totalCount > 0
              ? l10n.matchesOfTotal(widget.matchCount, widget.totalCount)
              : (l10n?.stepMatches(widget.matchCount) ??
                    "${widget.matchCount} matches"))
        : (widget.totalCount > 0
              ? (l10n != null
                    ? l10n.loadedMessagesCount(widget.totalCount)
                    : "${widget.totalCount} loaded messages")
              : null);

    final hintText = widget.totalCount > 0 && l10n != null
        ? l10n.filterInLoadedMessages(widget.totalCount)
        : (l10n?.searchResults ?? "Search results...");

    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        if (countText != null)
          Flexible(
            child: Padding(
              padding: const EdgeInsets.only(right: 12.0),
              child: Text(
                countText,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: Theme.of(context).textTheme.bodySmall?.copyWith(
                  color: Theme.of(context).colorScheme.onSurfaceVariant,
                ),
              ),
            ),
          ),
        Flexible(
          child: ConstrainedBox(
            key: const Key('message_search_bar_container'),
            // Floor: prefix + two suffix icons need ~110 px, so never squeeze
            // the field below 140. Below that the count text gives way instead.
            constraints: const BoxConstraints(
              minWidth: 140,
              maxWidth: 300,
              minHeight: 36,
              maxHeight: 36,
            ),
            child: TextField(
              key: const Key('message_search_bar_text_field'),
              controller: _controller,
              decoration: InputDecoration(
                hintText: hintText,
                prefixIcon: const Icon(Icons.search, size: 16),
                contentPadding: const EdgeInsets.symmetric(
                  vertical: 0,
                  horizontal: 8,
                ),
                border: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(18),
                  borderSide: BorderSide.none,
                ),
                filled: true,
                fillColor: Theme.of(
                  context,
                ).colorScheme.surfaceContainerHighest.withValues(alpha: 0.5),
                suffixIcon: IntrinsicWidth(
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      if (_controller.text.isNotEmpty)
                        IconButton(
                          icon: const Icon(Icons.clear, size: 14),
                          tooltip:
                              AppLocalizations.of(context)?.clear ?? 'Clear',
                          onPressed: () {
                            _controller.clear();
                            _onTextChanged("");
                          },
                          constraints: const BoxConstraints(
                            minWidth: 24,
                            minHeight: 24,
                          ),
                          padding: const EdgeInsets.all(4),
                          visualDensity: VisualDensity.compact,
                        ),
                      IconButton(
                        tooltip: widget.showNonMatches
                            ? (AppLocalizations.of(
                                    context,
                                  )?.hideNonMatchingMessages ??
                                  "Hide non-matching messages")
                            : (AppLocalizations.of(
                                    context,
                                  )?.showNonMatchesAsDimmed ??
                                  "Show non-matches as dimmed"),
                        icon: Icon(
                          widget.showNonMatches
                              ? Icons.visibility
                              : Icons.visibility_off,
                          size: 16,
                          color: widget.showNonMatches
                              ? Theme.of(context).primaryColor
                              : Colors.grey,
                        ),
                        onPressed: () => widget.onShowNonMatchesChanged(
                          !widget.showNonMatches,
                        ),
                        constraints: const BoxConstraints(
                          minWidth: 24,
                          minHeight: 24,
                        ),
                        padding: const EdgeInsets.all(4),
                        visualDensity: VisualDensity.compact,
                      ),
                    ],
                  ),
                ),
              ),
              style: const TextStyle(fontSize: 13),
              onChanged: _onTextChanged,
            ),
          ),
        ),
      ],
    );
  }
}
