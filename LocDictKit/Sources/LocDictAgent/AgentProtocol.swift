/// The local interface for agents and other programs.
///
/// The helper tool speaks this protocol with the app over a Unix domain socket that only the
/// current user can reach. The interface is off by default; without it there is no socket.
public enum AgentProtocol {
    /// Version of the wire format between the helper tool and the app.
    public static let version = 1
}
