import Foundation

// 由 tests/emby.mjs 编出来跑：「offline <样本在哪儿>」不连服务器；「live」听它一条条的命令
setvbuf(stdout, nil, _IOLBF, 0)
if CommandLine.arguments.dropFirst().first == "live" { await Live.run() } else { await Offline.run(CommandLine.arguments.dropFirst(2).first ?? ".") }
