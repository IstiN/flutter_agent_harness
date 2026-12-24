# iOS no-op pod for the onnxruntime FFI plugin.
#
# The onnxruntime 1.4.1 macOS pod ships its dylib in the package, but the
# iOS podspec depends on onnxruntime-objc 1.15.1 from a retired Azure CDN
# (404). The app only runs Silero VAD on macOS (VoiceLiveService._ensureVad
# disables it on every other platform), so iOS needs a resolvable empty pod
# to keep CocoaPods/pod-sync green without shipping dead native binaries.
Pod::Spec.new do |s|
  s.name             = 'onnxruntime'
  s.version          = '0.0.1'
  s.summary          = 'iOS no-op pod for the onnxruntime FFI plugin'
  s.homepage         = 'https://github.com/IstiN/flutter_agent_harness'
  s.license          = { :type => 'MIT' }
  s.author           = { 'Flutter Agent Harness' => 'dev@fa1.dev' }
  s.source           = { :path => '.' }
  s.preserve_paths   = 'onnxruntime.podspec'
  s.platform         = :ios, '16.0'
  s.static_framework = true
end
