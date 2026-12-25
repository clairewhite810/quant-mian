import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';

class NavigationSection {
  final IconData icon;
  final String label;
  const NavigationSection(this.icon, this.label);
}

class ScrollableNavigation extends StatefulWidget {
  final int selected;
  final ValueChanged<int> onSelected;
  final List<NavigationSection> sections;
  const ScrollableNavigation({
    super.key,
    required this.selected,
    required this.onSelected,
    required this.sections,
  });
  @override
  State<ScrollableNavigation> createState() => _ScrollableNavigationState();
}

class _ScrollableNavigationState extends State<ScrollableNavigation> {
  final controller = ScrollController();
  final keys = <int, GlobalKey>{};

  void reveal() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final item = keys[widget.selected]?.currentContext?.findRenderObject();
      if (item == null || !controller.hasClients) return;
      final position = controller.position;
      final viewport = RenderAbstractViewport.of(item);
      final start = viewport.getOffsetToReveal(item, 0).offset;
      final end = viewport.getOffsetToReveal(item, 1).offset;
      final offset = position.pixels;
      final lower = start < end ? start : end;
      final upper = start > end ? start : end;
      final target = offset
          .clamp(lower, upper)
          .clamp(position.minScrollExtent, position.maxScrollExtent)
          .toDouble();
      if ((offset - target).abs() < 0.5) return;
      if (MediaQuery.disableAnimationsOf(this.context)) {
        controller.jumpTo(target);
      } else {
        controller.animateTo(
          target,
          duration: const Duration(milliseconds: 140),
          curve: Curves.easeOut,
        );
      }
    });
  }

  @override
  void initState() {
    super.initState();
    reveal();
  }

  @override
  void didUpdateWidget(covariant ScrollableNavigation old) {
    super.didUpdateWidget(old);
    if (old.selected != widget.selected) reveal();
  }

  @override
  void dispose() {
    controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Container(
        decoration: const BoxDecoration(
          color: Colors.white,
          border: Border(top: BorderSide(color: Color(0xFFE2E8F0))),
          boxShadow: [
            BoxShadow(
              color: Color(0x0A0F172A),
              blurRadius: 10,
              offset: Offset(0, -2),
            ),
          ],
        ),
        child: SafeArea(
          top: false,
          child: SingleChildScrollView(
            controller: controller,
            key: const PageStorageKey('bottom-navigation-scroll'),
            scrollDirection: Axis.horizontal,
            padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 4),
            child: Row(
              children: List.generate(widget.sections.length, (i) {
                final section = widget.sections[i];
                final isSel = i == widget.selected;
                final color = isSel
                    ? const Color(0xFF0F766E)
                    : const Color(0xFF64748B);
                return Semantics(
                  selected: isSel,
                  button: true,
                  label: section.label,
                  child: ConstrainedBox(
                    key: keys.putIfAbsent(i, () => GlobalKey()),
                    constraints: const BoxConstraints(minWidth: 64, minHeight: 48),
                    child: InkWell(
                      borderRadius: BorderRadius.circular(12),
                      onTap: () => widget.onSelected(i),
                      child: AnimatedContainer(
                        duration: const Duration(milliseconds: 140),
                        margin: const EdgeInsets.symmetric(horizontal: 2),
                        padding: const EdgeInsets.symmetric(
                          horizontal: 10,
                          vertical: 5,
                        ),
                        decoration: BoxDecoration(
                          color: isSel
                              ? const Color(0xFF0F766E).withOpacity(0.10)
                              : Colors.transparent,
                          borderRadius: BorderRadius.circular(12),
                        ),
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Icon(section.icon, color: color, size: 20),
                            const SizedBox(height: 2),
                            Text(
                              section.label,
                              softWrap: false,
                              style: TextStyle(
                                fontSize: 11,
                                color: color,
                                fontWeight: isSel
                                    ? FontWeight.w700
                                    : FontWeight.w500,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                );
              }),
            ),
          ),
        ),
      );
}
