import asyncio, asyncssh, os, sys, traceback
class Server(asyncssh.SSHServer):
    def begin_auth(self, username):
        return True
    def password_auth_supported(self):
        return True
    def validate_password(self, username, password):
        return username == "fixture" and password == "fixture"
# WHARF_SFTP_READ_LOG: one "path<TAB>offset<TAB>bytes" line per SFTP READ
# served, so tests can see what left the server, read-ahead included.
read_log = open(os.environ["WHARF_SFTP_READ_LOG"], "a", buffering=1) if os.environ.get("WHARF_SFTP_READ_LOG") else None
class SlowReads(asyncssh.SFTPServer):
    async def read(self, file_obj, offset, size):
        await asyncio.sleep(0.01)
        data = super().read(file_obj, offset, size)
        if read_log:
            read_log.write(f"{os.fsdecode(file_obj.name)}\t{offset}\t{len(data)}\n")
        return data
async def main():
    root = os.path.abspath(sys.argv[1])
    ready = sys.argv[2]
    key = asyncssh.generate_private_key("ssh-ed25519")
    def make_sftp(chan):
        try:
            return SlowReads(chan, chroot=os.fsencode(root))
        except Exception:
            traceback.print_exc()
            raise
    await asyncssh.create_server(
        Server, "127.0.0.1", 2222,
        server_host_keys=[key],
        sftp_factory=make_sftp,
    )
    open(ready, "w").close()
    await asyncio.Future()
asyncio.run(main())
