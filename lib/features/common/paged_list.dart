import 'package:flutter/material.dart';
import '../../app/theme.dart';

/// A long list shown a page at a time: the first [pageSize] rows at once,
/// the next page as you near the end, with "Showing 50 of 1,240" below while
/// more are left. Select all and search still act on the whole list.
class PagedListView extends StatefulWidget {
  const PagedListView({
    super.key,
    required this.itemCount,
    required this.itemBuilder,
    this.pageSize = 50,
    this.padding,
    this.separator,
    this.physics,
    this.header,
  });

  final int itemCount;
  final IndexedWidgetBuilder itemBuilder;
  final int pageSize;
  final EdgeInsetsGeometry? padding;

  /// Drawn between rows, e.g. a Divider.
  final Widget? separator;
  final ScrollPhysics? physics;

  /// A row above the items (e.g. "Select all 120").
  final Widget? header;

  @override
  State<PagedListView> createState() => _PagedListViewState();
}

class _PagedListViewState extends State<PagedListView> {
  late int _shown = widget.pageSize;
  final _scroll = ScrollController();

  @override
  void initState() {
    super.initState();
    _scroll.addListener(_maybeMore);
  }

  @override
  void dispose() {
    _scroll.dispose();
    super.dispose();
  }

  int get _visible => _shown.clamp(0, widget.itemCount);

  void _maybeMore() {
    if (!_scroll.hasClients || _visible >= widget.itemCount) return;
    if (_scroll.position.extentAfter < 600) setState(() => _shown += widget.pageSize);
  }

  @override
  Widget build(BuildContext context) {
    // A short page on a tall screen can't scroll: fill it first.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _maybeMore();
    });
    final visible = _visible;
    final more = visible < widget.itemCount;
    final head = widget.header == null ? 0 : 1;
    final rows = visible + head + (more ? 1 : 0);
    return ListView.builder(
      controller: _scroll,
      physics: widget.physics,
      padding: widget.padding,
      itemCount: rows,
      itemBuilder: (context, i) {
        if (head == 1 && i == 0) return widget.header!;
        final index = i - head;
        if (index >= visible) return PagedListFooter(shown: visible, total: widget.itemCount);
        final row = widget.itemBuilder(context, index);
        final sep = widget.separator;
        return sep == null || index == visible - 1 ? row : Column(mainAxisSize: MainAxisSize.min, children: [row, sep]);
      },
    );
  }
}

/// "Showing 50 of 1,240" with a small spinner, below a list still loading more.
class PagedListFooter extends StatelessWidget {
  const PagedListFooter({super.key, required this.shown, required this.total});
  final int shown, total;

  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.symmetric(vertical: 16),
        child: Row(mainAxisAlignment: MainAxisAlignment.center, children: [
          const SizedBox.square(dimension: 14, child: CircularProgressIndicator(strokeWidth: 2)),
          const SizedBox(width: 10),
          Text('Showing $shown of $total', style: TextStyle(color: AppColors.of(context).muted, fontSize: 13)),
        ]),
      );
}
