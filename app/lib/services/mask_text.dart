String maskDeskText(String value) {
  var t = value.replaceAll(
    RegExp(
      r'-----BEGIN [^-\n]*PRIVATE KEY-----[\s\S]*?(?:-----END [^-\n]*PRIVATE KEY-----|$)',
    ),
    '[已隐藏私钥]',
  );
  t = t.replaceAllMapped(
    RegExp(
      r'''^([^\r\n]{0,64}?(?:password|passphrase|authorization|cookie|secret(?:[_-]?key)?|access[_-]?token|api[_-]?key|token)["']?\s*[:=]\s*).*$''',
      caseSensitive: false,
      multiLine: true,
    ),
    (m) => '${m[1]}[已隐藏]',
  );
  return t.replaceAll(
    RegExp(r'\b(?:sk-|ghp_|github_pat_|glpat-|AKIA)[A-Za-z0-9_-]{12,}'),
    '[已隐藏]',
  );
}
