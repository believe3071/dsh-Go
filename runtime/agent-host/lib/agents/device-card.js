// What a device is and can build, so that agents give work to one that can do it: system, size,
// tool versions and nothing else. Never a path, an account, an address or a variable: every other
// host reads it. Commands are fixed and run without a shell; what does not answer is left out.
import { execFile } from 'node:child_process';
import { existsSync } from 'node:fs';
import { readdir, readFile, realpath } from 'node:fs/promises';
import os from 'node:os';
import { dirname, join } from 'node:path';
import { fallbackLocateExecutable, pathKeyOf, splitPathEnv } from './cli-env.js';

const FRESH_MS = 6 * 60 * 60_000, PROBE_MS = 3_000, AT_ONCE = 4;
const TOOLS = ['node', 'python', 'git', 'java', 'go', 'rust', 'flutter', 'docker', 'xcode'];
const BUILDS = ['web', 'android', 'ios', 'macos', 'windows', 'linux', 'docker'];
const COMMANDS = {
  python: [['python3', 'python'], ['--version']], git: [['git'], ['--version']],
  go: [['go'], ['version']], rust: [['rustc'], ['--version']], docker: [['docker'], ['--version']],
};

/** The first number a command prints: `java` and some others print to stderr. */
const versionIn = text => /\d+(?:\.\d+)*/.exec(text ?? '')?.[0];

/** What a command printed, or undefined. A shim's child may keep the pipes open, so time is up even then. */
function runCommand(file, args, { env, signal }) {
  return new Promise(resolve => {
    let timer;
    const done = text => { clearTimeout(timer); resolve(text); };
    try {
      // At home: in a project, version managers would answer for it, or fetch what it asks for.
      const child = execFile(file, args, { env, signal, cwd: os.homedir(), killSignal: 'SIGKILL', windowsHide: true, maxBuffer: 64 * 1024 },
        (error, stdout, stderr) => done(error ? undefined : stdout.trim() || stderr.trim()));
      child.stdin?.end();
      timer = setTimeout(() => { child.kill('SIGKILL'); child.stdout.destroy(); child.stderr.destroy(); done(); }, PROBE_MS);
    } catch { done(); }
  });
}

/** At most AT_ONCE of them at a time. */
function gate() {
  const waiting = [];
  let running = 0;
  return async job => {
    if (running >= AT_ONCE) await new Promise(resolve => waiting.push(resolve)); else running += 1;
    try { return await job(); } finally { if (waiting.length) waiting.shift()(); else running -= 1; }
  };
}

const filled = dir => readdir(dir).then(names => names.length > 0, () => false);

/** `run` and `exists` are for tests. */
export async function probeDevice({ env = process.env, phone = false, platform = process.platform, type = os.type(), signal, run = runCommand, exists = existsSync } = {}) {
  const limited = gate(), pathKey = pathKeyOf(env, platform), tools = {}, builds = new Set();
  let childEnv = env;
  const ask = (file, args) => limited(() => run(file, args, { env: childEnv, signal }));
  // Only an .exe on Windows: a .cmd or .bat cannot run without a shell.
  const find = name => fallbackLocateExecutable(platform === 'win32' && !name.includes('.') ? `${name}.exe` : name, { env: childEnv, platform, existsSync: exists })?.executablePath;
  const version = async (names, args) => {
    for (const name of names) {
      const file = find(name), found = file && versionIn(await ask(file, args));
      if (found) return found;
    }
  };
  const size = { arch: os.arch(), cores: os.availableParallelism(), memoryGb: Math.round(os.totalmem() / 2 ** 30) };

  if (phone || platform === 'android') {
    // iOS runs the HarmonyOS host and says it is one; only the kernel tells. Neither starts programs of its own.
    if (platform === 'openharmony') return { os: type === 'Darwin' ? 'iOS' : 'HarmonyOS', ...size, tools: { node: process.versions.node }, builds: [] };
    const [release, python, git] = await Promise.all([
      ask('/system/bin/getprop', ['ro.build.version.release']), version(...COMMANDS.python), version(...COMMANDS.git),
    ]);
    return { os: ['Android', versionIn(release)].filter(Boolean).join(' '), ...size, tools: { node: process.versions.node, ...(python && { python }), ...(git && { git }) }, builds: find('npm') ? ['web'] : [] };
  }

  const mac = platform === 'darwin', windows = platform === 'win32';
  // Without developer tools, git, python3 and others in /usr/bin are stand-ins that open an installer.
  const developer = mac ? await ask('/usr/bin/xcode-select', ['-p']) : undefined;
  if (mac && !(developer && exists(developer))) {
    childEnv = { ...env, [pathKey]: splitPathEnv(env[pathKey], platform).filter(dir => !/^\/usr\/bin\/?$/.test(dir)).join(':') };
  }
  const java = async () => {
    let home = env.JAVA_HOME, file = home && join(home, 'bin', windows ? 'java.exe' : 'java');
    if (!file || !exists(file)) file = find('java');
    // This one is a stand-in on every Mac.
    if (mac && (!file || file === '/usr/bin/java')) {
      home = await ask('/usr/libexec/java_home', []);
      file = home && join(home, 'bin', 'java');
    }
    return file && versionIn(await ask(file, ['-version']));
  };
  // Read, not run: `flutter` is a script that may update itself first.
  const flutter = async () => {
    const file = find(windows ? 'flutter.bat' : 'flutter');
    return file && JSON.parse(await readFile(join(dirname(await realpath(file)), 'cache', 'flutter.version.json'), 'utf8')).frameworkVersion;
  };
  const system = async () => {
    if (mac) return ['macOS', versionIn(await ask('/usr/bin/sw_vers', ['-productVersion']))].filter(Boolean).join(' ');
    if (windows) return os.version();
    const release = await readFile('/etc/os-release', 'utf8').catch(() => '');
    const field = name => new RegExp(`^${name}=["']?([^"'\\n]*)`, 'm').exec(release)?.[1];
    return [field('NAME') ?? 'Linux', field('VERSION_ID')].filter(Boolean).join(' ');
  };
  const probes = {
    ...Object.fromEntries(Object.entries(COMMANDS).map(([name, command]) => [name, () => version(...command)])),
    node: () => version(['node'], ['--version']),
    java, flutter,
    // The command line tools alone have an xcodebuild too, which only fails.
    ...(developer && !developer.endsWith('/CommandLineTools') ? { xcode: () => version(['xcodebuild'], ['-version']) } : {}),
  };
  const sdk = [env.ANDROID_HOME, env.ANDROID_SDK_ROOT, mac ? join(os.homedir(), 'Library/Android/sdk')
    : windows ? env.LOCALAPPDATA && join(env.LOCALAPPDATA, 'Android', 'Sdk') : join(os.homedir(), 'Android/Sdk')].filter(Boolean);
  const [name, daemon, compiler, studio, ...androids] = await Promise.all([
    system(),
    // The client alone builds nothing.
    version(['docker'], ['version', '--format', '{{.Server.Version}}']),
    platform === 'linux' ? version(['cc', 'gcc', 'clang'], ['--version']) : undefined,
    windows && env['ProgramFiles(x86)'] ? ask(join(env['ProgramFiles(x86)'], 'Microsoft Visual Studio', 'Installer', 'vswhere.exe'),
      ['-latest', '-products', '*', '-requires', 'Microsoft.VisualStudio.Component.VC.Tools.x86.x64', '-property', 'installationVersion']) : undefined,
    ...sdk.map(async dir => await filled(join(dir, 'platforms')) && await filled(join(dir, 'build-tools'))),
    ...Object.entries(probes).map(async ([tool, probe]) => { const found = await probe().catch(() => undefined); if (found) tools[tool] = found; }),
  ]);
  if (tools.flutter || (tools.node && find(windows ? 'npm.cmd' : 'npm'))) builds.add('web');
  if (tools.java && androids.includes(true)) builds.add('android');
  if (tools.xcode) builds.add('ios').add('macos');
  if (versionIn(studio)) builds.add('windows');
  if (compiler && ['make', 'cmake', 'ninja'].some(find)) builds.add('linux');
  if (daemon) builds.add('docker');
  return { os: name, ...size, tools, builds: [...builds] };
}

/** A card from another host goes into what agents read: known fields, short, and no line of its own. */
export function cleanCard(card) {
  if (!card || typeof card !== 'object') return undefined;
  const words = value => (typeof value === 'string' ? value.replace(/[^\p{L}\p{N} .()/+_-]+/gu, ' ').trim().slice(0, 48) : '');
  const count = value => (Number.isSafeInteger(value) && value > 0 && value < 1e6 ? value : undefined);
  const system = words(card.os), arch = words(card.arch).slice(0, 16), cores = count(card.cores), memoryGb = count(card.memoryGb);
  return {
    ...(system && { os: system }), ...(arch && { arch }), ...(cores && { cores }), ...(memoryGb && { memoryGb }),
    tools: Object.fromEntries(TOOLS.map(tool => [tool, card.tools?.[tool]]).filter(([, version]) => typeof version === 'string' && /^\d[\w.+-]{0,31}$/.test(version))),
    builds: BUILDS.filter(target => Array.isArray(card.builds) && card.builds.includes(target)),
  };
}

/** One line for agents. */
export function cardLine(host, { os: system, arch, cores, memoryGb, tools, builds }) {
  const parts = [
    [system, arch, cores && `${cores} cores`, memoryGb && `${memoryGb} GB`].filter(Boolean).join(', '),
    Object.entries(tools).map(([tool, version]) => `${tool} ${version}`).join(', '),
    builds.length > 0 && `can build ${builds.join(', ')}`,
  ].filter(Boolean);
  return parts.length > 0 ? `On ${host}: ${parts.join('; ')}` : undefined;
}

/** This host's own card, looked up in the background and kept for a while. */
export class DeviceCard {
  #env;
  #phone;
  #probe;
  #at = -Infinity;
  #stop = new AbortController();
  value;

  /**
   * `env()` gives the environment agents are started with, as that of a program started from a window lacks
   * most of PATH; undefined until the scan for agents has worked it out, after which `refresh` is called again.
   */
  constructor({ env, phone, probe = probeDevice }) {
    this.#env = env;
    this.#phone = phone;
    this.#probe = probe;
  }

  refresh(changed, now = Date.now()) {
    if (this.#stop.signal.aborted || now - this.#at < FRESH_MS) return;
    const env = this.#env();
    if (!env) return;
    this.#at = now;
    void (async () => {
      const card = cleanCard(await this.#probe({ env, phone: this.#phone, signal: this.#stop.signal }));
      if (this.#stop.signal.aborted) return;
      this.value = card;
      changed();
    })().catch(() => {});
  }

  dispose() {
    this.#stop.abort();
  }
}
