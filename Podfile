platform :ios, '16.0'
use_frameworks! :linkage => :static

target 'BiliSync' do
  # mpv 内核（streamyfin fork：单静态 xcframework，含 vo=avfoundation，
  # 通过 AVSampleBufferDisplayLayer 出画，不依赖 Metal，seek 可播放中即时跳转）
  pod 'MPVKit', :podspec => 'https://raw.githubusercontent.com/streamyfin/MPVKit/1.1.1-av1/MPVKit.podspec'
end

post_install do |installer|
  installer.pods_project.targets.each do |target|
    target.build_configurations.each do |config|
      config.build_settings['IPHONEOS_DEPLOYMENT_TARGET'] = '16.0'
      config.build_settings['CODE_SIGNING_ALLOWED'] = 'NO'
    end
  end
end
