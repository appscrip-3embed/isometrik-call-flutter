#
# To learn more about a Podspec see http://guides.cocoapods.org/syntax/podspec.html.
# Run `pod lib lint isometrik_flutter_call.podspec` to validate before publishing.
#
Pod::Spec.new do |s|
  s.name             = 'isometrik_flutter_call'
  s.version          = '1.0.0'
  s.summary          = 'Flutter calling SDK bridge for CallKit/PushKit.'
  s.description      = <<-DESC
Flutter package that exposes iOS CallKit + PushKit primitives and
LiveKit-first call controls to Flutter applications.
                       DESC
  s.homepage         = 'https://github.com/isometrik/isometrik_flutter_call'
  s.license          = { :file => '../LICENSE' }
  s.author           = { 'Isometrik' => 'support@isometrik.io' }
  s.source           = { :path => '.' }
  # Same sources as the Swift package (isometrik_flutter_call/Package.swift).
  s.source_files = 'isometrik_flutter_call/Sources/isometrik_flutter_call/**/*.swift'
  # In-app incoming ringtone (iOS without CallKit, `usePushKit: false`) and the
  # privacy manifest (UserDefaults is a required-reason API).
  s.resource_bundles = {
    'isometrik_flutter_call_sounds' => ['isometrik_flutter_call/Sources/isometrik_flutter_call/Resources/*.m4a'],
    'isometrik_flutter_call_privacy' => ['isometrik_flutter_call/Sources/isometrik_flutter_call/PrivacyInfo.xcprivacy'],
  }
  s.dependency 'Flutter'
  # Same WebRTC-SDK as flutter_webrtc (CallKit notifies its RTCAudioSession).
  # No version here: flutter_webrtc pins an exact one, and a second pin breaks
  # `pod install` whenever the two drift apart.
  s.dependency 'WebRTC-SDK'
  s.platform = :ios, '17.0'

  # Flutter.framework does not contain a i386 slice.
  s.pod_target_xcconfig = { 'DEFINES_MODULE' => 'YES', 'EXCLUDED_ARCHS[sdk=iphonesimulator*]' => 'i386' }
  s.swift_version = '5.0'
end
