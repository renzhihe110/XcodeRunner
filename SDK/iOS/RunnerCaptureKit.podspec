Pod::Spec.new do |s|
  s.name = 'RunnerCaptureKit'
  s.version = '0.1.0'
  s.summary = 'Xcode Runner 开发用 iOS 实时网络采集组件'
  s.homepage = 'https://localhost/XcodeRunner'
  s.license = { :type => 'Proprietary', :text => 'Internal development use only. Adapted from Tailo / AnywhereKit; see SDK/NOTICE.md.' }
  s.author = 'Xcode Runner'
  s.source = { :path => '.' }
  s.platform = :ios, '13.0'
  s.swift_versions = ['5.0']
  s.static_framework = true
  s.source_files = 'Sources/RunnerCaptureKit/*.swift'
  s.frameworks = 'Foundation', 'Network'
end
