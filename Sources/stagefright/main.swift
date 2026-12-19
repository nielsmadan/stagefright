import CStagefrightTerminal
import Darwin
import StagefrightClient

sf_terminal_exec_if_requested(CommandLine.argc, CommandLine.unsafeArgv)
exit(StagefrightCommand.run(argc: CommandLine.argc, argv: CommandLine.unsafeArgv))
