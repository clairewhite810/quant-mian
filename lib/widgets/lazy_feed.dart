import 'package:flutter/material.dart';

/// The surrounding page builds light wrappers; expensive rows build on demand.
class DeferredRow extends StatelessWidget {
  final WidgetBuilder builder;
  const DeferredRow({super.key, required this.builder});
  @override
  Widget build(BuildContext context) => builder(context);
}

class LazyFeed extends StatelessWidget {
  final EdgeInsetsGeometry? padding;
  final List<Widget> children;
  const LazyFeed({super.key, this.padding, required this.children});
  @override
  Widget build(BuildContext context) => ListView.builder(
    key: key,
    padding: padding,
    itemCount: children.length,
    itemBuilder: (context, index) => children[index],
  );
}
