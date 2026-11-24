import asyncio, asyncssh, os, sys
class Server(asyncssh.SSHServer):
    def begin_auth(self, username):
        return True
    def password_auth_supported(self):
        return True
    def validate_password(self, username, password):
        return username == "fixture" and password == "fixture"
async def main():
    root = os.path.abspath(sys.argv[1])
    ready = sys.argv[2]
    key = asyncssh.generate_private_key("ssh-ed25519")
    await asyncssh.create_server(
        Server, "127.0.0.1", 2222,
        server_host_keys=[key],
        sftp_factory=lambda chan: asyncssh.SFTPServer(chan, chroot=root),
    )
    open(ready, "w").close()
    await asyncio.Future()
asyncio.run(main())
