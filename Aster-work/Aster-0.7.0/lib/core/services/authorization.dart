import '../domain/provider.dart';
import '../failures.dart';
import '../persistence/providers_dao.dart';

/// Default for [AuthorizationService.strictByDefault]: a first run may talk to
/// the provider the user just enabled without an extra permission ceremony.
bool _neverStrict() => false;

/// The single gate every outbound request passes through.
///
/// The doc's requirement is that data leaving the device is authorised per
/// (story × provider × category) and auditable. Centralising it means a new
/// feature cannot "accidentally" send memory to a provider: it must name a
/// category, and the category must be granted.
class AuthorizationService {
  AuthorizationService(this._dao, {bool Function()? strictByDefault})
      : strictByDefault = strictByDefault ?? _neverStrict;

  final ProviderDao _dao;

  /// Reads the "advanced privacy" switch. When it returns true nothing is sent
  /// without an explicit grant; when false (the default) enabling a text
  /// provider is enough to talk to it, which is what makes a first run work.
  final bool Function() strictByDefault;

  bool _granted(String storyId, String providerId, DataCategory category) {
    // An explicit row always wins, in both directions. Without this a denied
    // switch would be reopened by the convenience allowance below, which makes
    // the privacy screen a fake control.
    final bool? explicit = _dao.explicitGrant(storyId, providerId, category);
    if (explicit != null) return explicit;
    if (strictByDefault()) return false;
    // Image input is never part of the convenience allowance: it is new bytes
    // leaving the device, not the chat text the user just typed. It must be
    // granted per story and provider.
    if (category != DataCategory.chat) return false;
    final ProviderProfile? profile = _dao.byId(providerId);
    return profile != null && profile.enabled;
  }

  /// Throws [AuthorizationException] when the category is not granted.
  void assertAllowed({
    required String storyId,
    required String providerId,
    required DataCategory category,
    String? detail,
  }) {
    if (_granted(storyId, providerId, category)) return;
    throw AuthorizationException(
      switch (category) {
        DataCategory.chat => '这个故事还没有允许把对话发送给该接口',
        DataCategory.memory => '这个故事还没有允许把记忆摘要发送给该接口',
        DataCategory.vision => '这个故事还没有允许把图片发送给该接口',
        DataCategory.imagePrompt => '这个故事还没有允许把出图提示词发送给该接口',
        DataCategory.imageInput => '这个故事还没有允许把参考图片发送给该接口',
      },
      storyId: storyId,
      providerId: providerId,
      category: category.name,
    );
  }

  bool isAllowed(String storyId, String providerId, DataCategory category) =>
      _granted(storyId, providerId, category);

  /// Records what actually left the device. Called right before the request, not
  /// after, so a failed request still shows up in the audit trail.
  void record({
    required String id,
    required String storyId,
    required String providerId,
    required DataCategory category,
    required String destination,
    required String model,
    required int estimatedTokens,
    required DateTime at,
    String? turnId,
  }) {
    _dao.audit(OutboundAudit(
      id: id,
      storyId: storyId,
      providerId: providerId,
      category: category,
      turnId: turnId,
      estimatedTokens: estimatedTokens,
      model: model,
      destination: destination,
      createdAt: at,
    ));
  }

  /// Everything a story is currently allowed to send, for the privacy screen.
  Map<String, bool> matrixFor(String storyId) => _dao.grants(storyId);
  void setGrant({
    required String storyId,
    required String providerId,
    required DataCategory category,
    required bool allowed,
    required DateTime at,
  }) {
    _dao.setGrant(storyId, providerId, category, allowed, at);
  }

  /// Revokes everything for a story (used by "forget this story's permissions").
  void revokeAll(String storyId, String providerId) => _dao.clearGrants(storyId, providerId);
}

/// Reduces a base URL to `scheme://host[:port]` for the audit trail.
///
/// Users routinely put the key in the URL (`?key=…`, `?token=…`, `user:pass@`),
/// and the audit table is plain SQLite. Storing the full string would copy the
/// secret out of the keystore into the database, which the schema promises never
/// happens.
String sanitizeDestination(String baseUrl) {
  final Uri? uri = Uri.tryParse(baseUrl);
  if (uri == null || uri.host.isEmpty) {
    // Not a URL we can parse (or a bare host): keep only what precedes a query
    // or fragment so nothing secret can survive.
    final int cut = baseUrl.indexOf(RegExp(r'[?#]'));
    final String head = cut < 0 ? baseUrl : baseUrl.substring(0, cut);
    final int at = head.lastIndexOf('@');
    return (at < 0 ? head : head.substring(at + 1)).trim();
  }
  final String scheme = uri.scheme.isEmpty ? 'https' : uri.scheme;
  // `hasPort` is true only when the authority literally carried a port, so it
  // survives userinfo (`https://user:pass@host:8080`), which a substring test
  // on '://host:' would miss.
  final bool defaultPort = (scheme == 'http' && uri.port == 80) ||
      (scheme == 'https' && uri.port == 443);
  return uri.hasPort && !defaultPort
      ? '$scheme://${uri.host}:${uri.port}'
      : '$scheme://${uri.host}';
}
