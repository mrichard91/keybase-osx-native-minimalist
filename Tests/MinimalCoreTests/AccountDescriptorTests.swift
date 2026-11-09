import XCTest
import Foundation
@testable import MinimalCore

final class AccountDescriptorTests: XCTestCase {
    func testAccountExecClosesDescriptorsAboveLoweredLimitsAndKeepsControllingTerminal() async throws {
        // Lower limits only in a disposable C fixture, never in the test runner.
        // Link the production shim so this also exercises its post-fork path.
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let executable = directory.appendingPathComponent("descriptor-fixture")
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let shim = root.appendingPathComponent("Sources/CKeybaseProcess")
        let source = #"""
        #include "CKeybaseProcess.h"
        #include <errno.h>
        #include <fcntl.h>
        #include <stdio.h>
        #include <sys/resource.h>
        #include <unistd.h>

        int main(int argc, char **argv) {
            if (argc > 1) {
                for (int fd = 3; fd < 128; ++fd) {
                    if (fcntl(fd, F_GETFD) != -1 || errno != EBADF) {
                        printf("UNRELATED DESCRIPTOR INHERITED: %d\n", fd); return 90;
                    }
                }
                if (!isatty(0) || !isatty(1) || !isatty(2)) return 91;
                int tty = open("/dev/tty", O_RDWR | O_CLOEXEC);
                if (tty < 0) return 92;
                int owns_tty = tcgetpgrp(tty) == getpgrp() && getsid(0) == getpid();
                close(tty);
                if (!owns_tty) return 93;
                puts("DESCRIPTORS CLOSED; CONTROLLING TERMINAL READY");
                return 0;
            }
            struct rlimit limit;
            if (getrlimit(RLIMIT_NOFILE, &limit)) return 80;
            if (limit.rlim_cur <= 100) {
                limit.rlim_cur = 101;
                if (setrlimit(RLIMIT_NOFILE, &limit)) return 81;
            }
            int marker[2];
            if (pipe(marker)) return 82;
            if (write(marker[1], "INERT FIXTURE", 13) != 13 || dup2(marker[0], 100) < 0) return 83;
            close(marker[0]); close(marker[1]);
            // A previously open descriptor survives lowering either limit.
            // Neither limit is therefore an upper bound on inherited handles.
            limit.rlim_cur = 64; limit.rlim_max = 64;
            if (setrlimit(RLIMIT_NOFILE, &limit)) return 84;
            char *env[] = {"PATH=/usr/bin:/bin", NULL};
            pid_t pid = 0; int master = -1;
            if (kb_spawn_account(argv[0], 0, env, &pid, &master)) return 85;
            close(100);
            int status = 86, exited = 0;
            for (int attempt = 0; attempt < 300; ++attempt) {
                char output[1024];
                ssize_t n = read(master, output, sizeof(output));
                if (n > 0) write(1, output, (size_t)n);
                int state = kb_process_peek(pid, &status);
                if (state != 0) {
                    exited = state > 0;
                    while ((n = read(master, output, sizeof(output))) > 0) write(1, output, (size_t)n);
                    break;
                }
                usleep(10000);
            }
            kb_process_stop(pid, 0, 0);
            close(master);
            return exited ? status : 87;
        }
        """#
        let compilation = try await ProcessRunner.run(executable: URL(fileURLWithPath: "/usr/bin/cc"),
            arguments: ["-x", "c", "-", shim.appendingPathComponent("Process.c").path,
                        "-I", shim.appendingPathComponent("include").path, "-o", executable.path],
            input: Data(source.utf8), timeout: 30)
        XCTAssertEqual(compilation.status, 0, String(decoding: compilation.stderr, as: UTF8.self))
        guard compilation.status == 0 else { return }
        let result = try await ProcessRunner.run(executable: executable, arguments: [], timeout: 5)
        XCTAssertEqual(result.status, 0, String(decoding: result.stdout + result.stderr, as: UTF8.self))
        XCTAssertTrue(String(decoding: result.stdout, as: UTF8.self)
            .contains("DESCRIPTORS CLOSED; CONTROLLING TERMINAL READY"))
    }
}
