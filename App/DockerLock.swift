import Foundation

/// `docker restart` leaves a container stopped for a moment, and a prune at that moment deletes it.
/// A remote command can outlive its SSH connection, so it holds the lock itself.
enum DockerLock: String, Sendable {
    case shared = "-s", exclusive = "-x"

    static let refusal = "ranger-docker-locked"

    /// A server without `flock`, or an account without its own home directory, runs the command without the lock.
    /// Servers can share a home directory, so the name of the file holds the name of the server.
    /// `<>` does not change a file that exists and does not wait for a pipe.
    var script: String {
        """
        lock="$HOME/.ranger-docker-$(uname -n).lock"
        if command -v flock >/dev/null 2>&1 && [ -O "$HOME" ] && (umask 077; : <>"$lock") 2>/dev/null; then
            exec 9<>"$lock"
            # `ksh` passes descriptor 9 to a program only with a redirect. Only a lock that another command holds fails without a message.
            reason=$(flock \(rawValue) -n 9 9<&9 2>&1) || [ -n "$reason" ] || { printf '\\n%s\\n' \(Self.refusal); exit 0; }
        fi
        # A process that Docker leaves behind must not keep the lock.
        without_lock() { (exec 9>&-; exec "$@"); }
        """
    }
}
