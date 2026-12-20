#
# To learn more about a Podspec see http://guides.cocoapods.org/syntax/podspec.html.
# Run `pod lib lint desktop_drop.podspec` to validate before publishing.
#
Pod::Spec.new do |s|
  s.name             = 'desktop_drop'
  s.version          = '0.0.1'
  s.summary          = 'Receives files dragged into a Flutter app.'
  s.description      = <<-DESC
Receives files dragged into a Flutter app from another one.
                       DESC
  s.homepage         = 'https://github.com/MixinNetwork/flutter-plugins/tree/main/packages/desktop_drop'
  s.license          = { :file => '../LICENSE' }
  s.author           = { 'Mixin Network' => 'https://github.com/MixinNetwork' }
  s.source           = { :path => '.' }
  s.source_files     = 'desktop_drop/Sources/desktop_drop/**/*.swift'
  s.resource_bundles = { 'desktop_drop_privacy' => ['desktop_drop/Sources/desktop_drop/PrivacyInfo.xcprivacy'] }
  s.dependency 'Flutter'

  s.platform = :ios, '14.0'
  s.pod_target_xcconfig = { 'DEFINES_MODULE' => 'YES' }
  s.swift_version = '5.0'
end
