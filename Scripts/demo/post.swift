import Foundation
DistributedNotificationCenter.default().postNotificationName(.init("com.jeet.LensStage"), object: CommandLine.arguments.dropFirst().joined(separator: " "), userInfo: nil, deliverImmediately: true)
