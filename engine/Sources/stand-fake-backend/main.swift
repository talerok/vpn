import Foundation

// Подставной amnezia-box для стенда.
//
// Понимает ровно те три команды, которыми демон пользуется: `version`, `check` и
// `run`. Туннеля не поднимает, сети не трогает. На `run` печатает строку раз в
// полсекунды — именно так ведёт себя настоящий backend на живом трафике, и именно
// это важно: процесс, который молчит, не заметит оборванного вывода и переживёт то,
// чего настоящий не переживёт.
//
// Пишет через write(2) без буфера и SIGPIPE не перехватывает: реакция на оборванную
// трубу должна быть такой же, как у процесса, которого никто специально не
// защищал.

func say(_ line: String) {
    FileHandle.standardOutput.write(Data((line + "\n").utf8))
}

let arguments = Array(CommandLine.arguments.dropFirst())

switch arguments.first {
case "version":
    say("stand-fake-backend 0.0.0")
    exit(0)

case "check":
    exit(0)

case "run":
    say("INFO fake backend started pid=\(getpid())")
    signal(SIGTERM, SIG_IGN)
    let termination = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
    termination.setEventHandler {
        say("INFO fake backend stopping")
        exit(0)
    }
    termination.resume()

    let ticker = DispatchSource.makeTimerSource(queue: .main)
    ticker.schedule(deadline: .now() + .milliseconds(500), repeating: .milliseconds(500))
    ticker.setEventHandler { say("INFO traffic") }
    ticker.resume()
    dispatchMain()

default:
    FileHandle.standardError.write(Data("unknown command\n".utf8))
    exit(2)
}
