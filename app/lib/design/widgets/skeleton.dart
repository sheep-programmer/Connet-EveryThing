import 'package:flutter/material.dart';
import 'package:shimmer/shimmer.dart';

import '../motion.dart';
import '../tokens.dart';

/// 加载占位：一块带流光扫过的圆角灰块；减少动态效果时只显示静态块。
class CetSkeleton extends StatelessWidget {
  const CetSkeleton({super.key, this.height = 14, this.width, this.radius = 8});

  final double height;
  final double? width;
  final double radius;

  @override
  Widget build(BuildContext context) {
    final c = context.cet;
    final block = Container(
      width: width,
      height: height,
      decoration: BoxDecoration(
        color: c.surfaceRaised,
        borderRadius: BorderRadius.circular(radius),
      ),
    );
    if (CetMotion.reduced(context)) return block;
    return Shimmer.fromColors(
      baseColor: c.surfaceRaised,
      highlightColor: c.surfaceSunken,
      child: block,
    );
  }
}

/// 一组列表行的骨架：圆角头像 + 两行文字。
class CetSkeletonList extends StatelessWidget {
  const CetSkeletonList({super.key, this.count = 4});

  final int count;

  @override
  Widget build(BuildContext context) {
    return Column(
      children: [
        for (var i = 0; i < count; i++)
          const Padding(
            padding: EdgeInsets.symmetric(vertical: 8),
            child: Row(
              children: [
                CetSkeleton(width: 40, height: 40, radius: 12),
                SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      CetSkeleton(width: 160, height: 13),
                      SizedBox(height: 8),
                      CetSkeleton(width: 96, height: 11),
                    ],
                  ),
                ),
              ],
            ),
          ),
      ],
    );
  }
}
