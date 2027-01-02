// What both ends of the line to a DSH ACP process agree on (dsh-line.js, dsh-line-plugin.js): JSON, one frame to a line.
export const LINE_ENV = 'DSH_GO_LINE';

const FIRST_MOST = 4096; // characters; whoever sends more has not said who it is

export function readFrames(socket, receive) {
  let rest = '', most = FIRST_MOST;
  socket.setEncoding('utf8');
  socket.on('data', chunk => {
    let from = rest.length;
    rest += chunk;
    try {
      for (let end; (end = rest.indexOf('\n', from)) >= 0; from = 0) {
        const line = rest.slice(0, end);
        rest = rest.slice(end + 1);
        receive(JSON.parse(line));
        most = Infinity; // pictures come in one frame
      }
      if (rest.length > most) socket.destroy();
    } catch { socket.destroy(); }
  });
}
