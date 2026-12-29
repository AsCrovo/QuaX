import 'package:flutter/rendering.dart';

typedef _LaidOutItem = ({int index, double top, double bottom});

/// The item covering the viewport's top edge and how many pixels of it are scrolled above that edge.
typedef CoveringItem = ({int index, double pixelOffset});

/// Returns the first item whose top is visible. If there is none, returns the item that covers the top of the screen.
int? topItemIndex({required RenderBox viewport, required int anchor, RenderObject? above, RenderObject? below}) {
  final top = viewport.localToGlobal(Offset.zero).dy;
  final bottom = top + viewport.size.height;
  final visible = _visibleItems(top: top, bottom: bottom, anchor: anchor, above: above, below: below);
  return (_highest(visible.where((child) => child.top >= top && child.top < bottom)) ?? _highest(visible))?.index;
}

/// Returns the item covering the top edge of [viewport] (or the highest visible item),
/// with the pixel distance from the item's top edge to the viewport's top edge.
CoveringItem? topCoveringItem({
  required RenderBox viewport,
  required int anchor,
  RenderObject? above,
  RenderObject? below,
}) {
  final top = viewport.localToGlobal(Offset.zero).dy;
  final bottom = top + viewport.size.height;
  final visible = _visibleItems(top: top, bottom: bottom, anchor: anchor, above: above, below: below)
      .where((child) => child.top < bottom);
  final target = _highest(visible.where((child) => child.top <= top)) ?? _highest(visible);
  if (target == null) return null;
  return (index: target.index, pixelOffset: target.top < top ? top - target.top : 0.0);
}

List<_LaidOutItem> _visibleItems({
  required double top,
  required double bottom,
  required int anchor,
  RenderObject? above,
  RenderObject? below,
}) => [
  ..._children(above).map((child) => (index: anchor - 1 - child.index, top: child.top, bottom: child.bottom)),
  ..._children(below).map((child) => (index: anchor + child.index, top: child.top, bottom: child.bottom)),
].where((child) => child.bottom > top).toList();

_LaidOutItem? _highest(Iterable<_LaidOutItem> items) =>
    items.fold<_LaidOutItem?>(null, (highest, item) => highest == null || item.top < highest.top ? item : highest);

Iterable<_LaidOutItem> _children(RenderObject? sliver) sync* {
  if (sliver is! RenderSliverMultiBoxAdaptor) return;
  for (var child = sliver.firstChild; child != null; child = sliver.childAfter(child)) {
    final top = child.localToGlobal(Offset.zero).dy;
    yield (
      index: (child.parentData as SliverMultiBoxAdaptorParentData).index!,
      top: top,
      bottom: top + child.size.height
    );
  }
}
