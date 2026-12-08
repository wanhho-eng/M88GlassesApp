"use strict";
const net = require("node:net");
const fs = require("node:fs");
const fixturePath = process.argv[2];
const portPath = process.argv[3];
const modes = ["epsv", "pasv", "list", "nlst", "auth", "truncated", "stalled", "empty"];
const ports = {};
const servers = [];
const sockets = new Set();

async function start(mode) {
  const server = net.createServer(control => {
    sockets.add(control);
    let buffer = "";
    let dataServer;
    let dataSocket;
    let waitForData;
    const reply = text => control.write(text + "\r\n");
    control.on("error", () => {});
    control.on("close", () => {
      sockets.delete(control);
      if (dataSocket) dataSocket.destroy();
      if (dataServer) dataServer.close();
    });
    control.write("220-M88 test\r\nfragment");
    setTimeout(() => control.write("ed greeting\r\n220 Ready\r\n"), 8);
    async function passive(extended) {
      dataSocket = undefined;
      if (dataServer) dataServer.close();
      waitForData = new Promise(resolve => {
        dataServer = net.createServer(socket => {
          dataSocket = socket;
          socket.on("error", () => {});
          resolve(socket);
        });
        dataServer.listen(0, "127.0.0.1", () => {
          const port = dataServer.address().port;
          if (extended) reply("229 Passive (|||" + port + "|)");
          else reply("227 Passive (203,0,113,77," + (port >> 8) + "," + (port & 255) + ")");
        });
      });
    }
    async function deliver(bytes) {
      reply("150 Opening data");
      const socket = dataSocket || await waitForData;
      // Fragmented binary payload; the client's receive boundary is not a JPEG boundary.
      const half = Math.max(1, Math.floor(bytes.length / 2));
      socket.write(bytes.subarray(0, half));
      setTimeout(() => {
        socket.end(bytes.subarray(half));
        reply("226 Transfer complete");
        dataServer.close();
      }, 10);
    }
    async function command(line) {
      const space = line.indexOf(" ");
      const verb = space < 0 ? line : line.slice(0, space);
      const argument = space < 0 ? "" : line.slice(space + 1);
      const fixture = fs.readFileSync(fixturePath);
      const size = fixture.length + (mode === "truncated" ? 10 : 0);
      if (["DELE", "STOR", "APPE", "RNFR", "RNTO"].includes(verb)) {
        console.error("Unexpected mutating command: " + verb);
        process.exit(4);
      }
      switch (verb) {
        case "USER": reply(mode === "auth" ? "530 Denied" : "331 Password"); break;
        case "PASS": reply(argument === "123456" ? "230 Logged in" : "530 Denied"); break;
        case "TYPE": reply("200 Binary"); break;
        case "OPTS": reply("200 UTF8"); break;
        case "EPSV":
          if (mode === "pasv") reply("502 EPSV unsupported");
          else await passive(true);
          break;
        case "PASV": await passive(false); break;
        case "MLSD":
          if (mode === "list" || mode === "nlst") { reply("502 Unsupported"); break; }
          await deliver(Buffer.from(mode === "empty"
            ? "type=file;size=4; video.mp4\r\n"
            : "type=file;size=" + size + ";modify=20261208090000; image-2.jpg\r\n"
              + "type=file;size=" + size + ";modify=20261208090100; image-10.jpg\r\n"
              + "type=dir;size=0; fake.jpg\r\n"));
          break;
        case "LIST":
          if (mode === "nlst") { reply("502 Unsupported"); break; }
          await deliver(Buffer.from(mode === "empty" ? "total 0\r\n"
            : "-rw-r--r-- 1 owner group " + size + " Dec 8 09:01 image-10.jpg\r\n"));
          break;
        case "NLST":
          await deliver(Buffer.from(mode === "empty" ? "video.mp4\r\n" : "video.mp4\r\nimage-10.jpg\r\n"));
          break;
        case "SIZE": reply("213 " + size); break;
        case "RETR":
          if (argument !== "image-10.jpg") { reply("550 Wrong selection"); break; }
          if (mode === "stalled") { reply("150 Opening data"); break; }
          await deliver(fixture);
          break;
        case "QUIT": reply("221 Bye"); control.end(); break;
        default: reply("502 Unknown");
      }
    }
    let chain = Promise.resolve();
    control.on("data", chunk => {
      buffer += chunk.toString("utf8");
      while (buffer.includes("\r\n")) {
        const end = buffer.indexOf("\r\n");
        const line = buffer.slice(0, end);
        buffer = buffer.slice(end + 2);
        chain = chain.then(() => command(line)).catch(() => control.destroy());
      }
    });
  });
  servers.push(server);
  await new Promise(resolve => server.listen(0, "127.0.0.1", resolve));
  ports[mode] = server.address().port;
}

(async () => {
  for (const mode of modes) await start(mode);
  fs.writeFileSync(portPath, JSON.stringify(ports));
})();
process.on("SIGTERM", () => {
  for (const socket of sockets) socket.destroy();
  for (const server of servers) server.close();
  process.exit(0);
});
