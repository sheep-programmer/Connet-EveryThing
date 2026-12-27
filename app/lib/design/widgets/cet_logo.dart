import 'package:flutter/widgets.dart';

class CetLogo extends StatelessWidget {
  const CetLogo({super.key, required this.size});

  final double size;

  @override
  Widget build(BuildContext context) => Image.asset(
    'assets/branding/cet-mark.png',
    width: size,
    height: size,
    filterQuality: FilterQuality.medium,
    excludeFromSemantics: true,
  );
}
