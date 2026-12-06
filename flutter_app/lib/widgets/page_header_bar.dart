import 'package:flutter/material.dart';

import '../design/design_tokens.dart';

/// Unified top toolbar for desktop pages.
/// Uses a responsive Wrap layout so controls never trigger horizontal RenderFlex
/// overflows when the desktop window is resized.
class PageHeaderBar extends StatelessWidget {
  final Widget? title;
  final List<Widget> children;
  final EdgeInsetsGeometry padding;

  const PageHeaderBar({
    super.key,
    this.title,
    required this.children,
    this.padding = const EdgeInsets.symmetric(
      horizontal: AppSpacing.lg,
      vertical: 10,
    ),
  });

  @override
  Widget build(BuildContext context) {
    final semantic = AppSemanticColors.of(context);
    return Container(
      width: double.infinity,
      padding: padding,
      decoration: BoxDecoration(
        color: semantic.surfaceElevated,
        border: Border(
          bottom: BorderSide(color: semantic.borderSubtle),
        ),
      ),
      child: Wrap(
        spacing: 10,
        runSpacing: AppSpacing.sm,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: [
          if (title != null)
            SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              physics: const NeverScrollableScrollPhysics(),
              child: title!,
            ),
          ...children,
        ],
      ),
    );
  }
}

/// Compact semantic status pill used across toolbars, sidebars, and lists.
class StatusPill extends StatelessWidget {
  final String label;
  final Color color;
  final bool showDot;
  final IconData? icon;
  final bool filled;

  const StatusPill({
    super.key,
    required this.label,
    required this.color,
    this.showDot = false,
    this.icon,
    this.filled = false,
  });

  @override
  Widget build(BuildContext context) {
    final bg = filled ? color : color.withValues(alpha: 0.14);
    final fg = filled ? Colors.white : color;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
      decoration: BoxDecoration(
        color: bg,
        borderRadius: BorderRadius.circular(AppRadius.sm),
        border: filled
            ? null
            : Border.all(color: color.withValues(alpha: 0.32), width: 1),
      ),
      child: LayoutBuilder(
        builder: (context, constraints) {
          final text = Text(
            label,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              fontSize: AppFontSize.sm,
              fontWeight: FontWeight.w600,
              color: fg,
              height: 1.2,
            ),
          );
          return Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (showDot) ...[
                Container(
                  width: 6,
                  height: 6,
                  decoration: BoxDecoration(
                    color: fg,
                    shape: BoxShape.circle,
                  ),
                ),
                const SizedBox(width: 5),
              ] else if (icon != null) ...[
                Icon(icon, size: 12, color: fg),
                const SizedBox(width: 4),
              ],
              if (constraints.hasBoundedWidth) Flexible(child: text) else text,
            ],
          );
        },
      ),
    );
  }
}
