import '../../core/domain/provider.dart';
import 'anthropic.dart';
import 'gemini.dart';
import 'text_generation.dart';

/// Builds the exact JSON body the wire adapter would send for [request].
///
/// Pure local transformation: no headers are fetched and no network is touched.
/// Keeping this in one place lets the Prompt structure panel show both the
/// logical message sequence and the post-adapter HTTP payload without drift.
Map<String, Object?> buildAdapterRequestBody(
  ProviderProfile profile,
  GenerationRequest request,
) {
  switch (profile.kind) {
    case ProviderKind.anthropic:
      return AnthropicAdapter(
        profile: profile,
        secret: (_) async => null,
      ).buildBody(request);
    case ProviderKind.gemini:
      return GeminiAdapter(
        profile: profile,
        secret: (_) async => null,
      ).buildBody(request);
    case ProviderKind.openAiCompatible:
    case ProviderKind.comfyUi:
    case ProviderKind.openAiImage:
    case ProviderKind.stability:
    case ProviderKind.volcanoArk:
      return request.toBody(profile.capabilities);
  }
}

/// Header preview with all secret values masked. Never resolves the keychain.
Map<String, String> redactedRequestHeaders(ProviderProfile profile) {
  final Map<String, String> out = <String, String>{
    'content-type': 'application/json',
  };
  if (profile.secretRef != null && profile.secretRef!.isNotEmpty) {
    final String keyHeader = switch (profile.kind) {
      ProviderKind.anthropic => 'x-api-key',
      ProviderKind.gemini => 'x-goog-api-key',
      _ => 'authorization',
    };
    out[keyHeader] = '*** (redacted)';
  }
  profile.extraHeaders.forEach((String key, String value) {
    final String lower = key.toLowerCase();
    final bool sensitive = lower.contains('authorization') ||
        lower.contains('api-key') ||
        lower.contains('apikey') ||
        lower.contains('token') ||
        lower.contains('cookie') ||
        lower.contains('secret');
    out[key] = sensitive ? '*** (redacted)' : value;
  });
  return out;
}
