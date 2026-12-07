# ONNX Runtime runs the beauty filter's face models (.onnx) on the phone, through Core ML where it can.
# Its Swift package repository on GitHub went away in November 2026; this is the publisher's own pod.
platform :ios, '17.0'
use_frameworks! :linkage => :static

target 'StashApp' do
  pod 'onnxruntime-objc', '1.30.0'
end

post_install do |installer|
  installer.pods_project.targets.each do |target|
    target.build_configurations.each do |config|
      config.build_settings['IPHONEOS_DEPLOYMENT_TARGET'] = '17.0'
      config.build_settings['CODE_SIGNING_ALLOWED'] = 'NO'
    end
  end
end
