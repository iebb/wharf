import os, sys
from impacket import smbserver
from impacket import smb3structs
from impacket.nt_errors import STATUS_END_OF_FILE
from impacket.ntlm import compute_lmhash, compute_nthash

root = os.path.abspath(sys.argv[1])
port = int(sys.argv[2])
server = smbserver.SimpleSMBServer(listenAddress="127.0.0.1", listenPort=port)
server.addShare("share", root, readOnly="no")
server.setSMB2Support(True)
server.addCredential("fixture", 0, compute_lmhash("fixture"), compute_nthash("fixture"))

# Impacket returns a normal READ response with STATUS_END_OF_FILE. SMB2 requires
# the error structure for a non-success status; go-smb2 rejects that framing.
original_read = smbserver.SMB2Commands.smb2Read
def read_with_valid_eof(conn_id, smb_server, packet):
    commands, packets, status = original_read(conn_id, smb_server, packet)
    if status == STATUS_END_OF_FILE:
        response = smb3structs.SMB2Error()
        response["ByteCount"] = 1
        response["ErrorData"] = b"\x00"
        return [response], None, status
    return commands, packets, status
server.getServer().hookSmb2Command(smb3structs.SMB2_READ, read_with_valid_eof)
server.start()
