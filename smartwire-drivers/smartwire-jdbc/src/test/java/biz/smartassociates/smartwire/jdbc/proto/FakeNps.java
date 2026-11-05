package biz.smartassociates.smartwire.jdbc.proto;

import java.io.DataInputStream;
import java.io.IOException;
import java.io.OutputStream;
import java.net.ServerSocket;
import java.net.Socket;
import java.util.ArrayList;
import java.util.Collections;
import java.util.List;

/** Answers 'N' to every handshake frame (including SSL_NEGOTIATE), then
 *  sends 'R' + authCode after CLIENT_DONE (1000). Records every opcode. */
/** Test helper, not a test: not listed in run-tests.sh. */
final class FakeNps implements AutoCloseable {
    final ServerSocket srv;
    final List<Integer> opcodes = Collections.synchronizedList(new ArrayList<>());
    final Thread thread;

    FakeNps(int authCode) throws IOException {
        srv = new ServerSocket(0);
        thread = new Thread(() -> {
            try (Socket s = srv.accept()) {
                DataInputStream in = new DataInputStream(s.getInputStream());
                OutputStream out = s.getOutputStream();
                while (true) {
                    int len = in.readInt();
                    byte[] body = in.readNBytes(len - 4);
                    int op = ((body[0] & 0xFF) << 8) | (body[1] & 0xFF);
                    opcodes.add(op);
                    if (op == 1000) {
                        out.write('R');
                        out.write(new byte[]{(byte) (authCode >>> 24), (byte) (authCode >>> 16),
                            (byte) (authCode >>> 8), (byte) authCode});
                        out.flush();
                        return;   // close: a client that goes on fails with EOF, never hangs
                    } else {
                        out.write('N');
                        out.flush();
                    }
                }
            } catch (IOException ignored) {
                // client closed
            }
        });
        thread.setDaemon(true);
        thread.start();
    }

    int port() { return srv.getLocalPort(); }

    List<Integer> seen() throws InterruptedException {
        Thread.sleep(200);
        synchronized (opcodes) { return new ArrayList<>(opcodes); }
    }

    @Override public void close() throws IOException { srv.close(); }
}


