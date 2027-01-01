platform :ios, '15.0'
use_frameworks!

target 'BiliSync' do
  # 播放内核（双内核：mpv 默认 + AVPlayer 兜底；VLC 已移除——iOS 上它无法自定义请求头、
  # 必走 LocalMediaProxy 中继，TS 直链反复 discontinuity / 无参考时钟导致归零，且 iDroid 上 TLS 握手报错频繁）
  # mpv（三端统一，对齐 PC/安卓）：iOS 15.0+，LGPL，含 vo=avfoundation
  # 直连带 Cookie/Referer/UA，无需 LocalMediaProxy 中继，根治夸克 TS 直链归零
  pod 'MPVKit', :podspec => 'https://raw.githubusercontent.com/streamyfin/MPVKit/1.1.1-av1/MPVKit.podspec'
end

post_install do |installer|
  installer.pods_project.targets.each do |target|
    target.build_configurations.each do |config|
      config.build_settings['IPHONEOS_DEPLOYMENT_TARGET'] = '15.0'
      config.build_settings['CODE_SIGNING_ALLOWED'] = 'NO'
    end
  end
end
