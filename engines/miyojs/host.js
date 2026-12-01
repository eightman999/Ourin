'use strict';
// Serial line framing for upstream MiyoJS and its actual legacy SHIOLINK parser.
// The original entrypoint treats arbitrary pipe chunks as complete lines and
// starts overlapping promise chains. Keep dictionary/engine behavior unchanged.
const readline = require('readline');
const fs = require('node:fs');
const path = require('node:path');
const { createRequire, registerHooks } = require('node:module');
const { pathToFileURL } = require('node:url');
const selection = require('./entry-selection');
const miyoEntry = require.resolve('./packages/node_modules/miyojs/lib/miyo.js');
const miyoURL = pathToFileURL(miyoEntry).href;
const ghostRoot = fs.realpathSync('.');
const ghostModules = path.join(ghostRoot, 'node_modules');
const requireFromGhost = createRequire(path.join(ghostRoot, 'package.json'));

// Miyo resolves bare filter names relative to its own bundled package. Let it
// find additional filters shipped alongside the ghost's original dictionaries.
registerHooks({
  resolve(specifier, context, nextResolve) {
    try {
      return nextResolve(specifier, context);
    } catch (error) {
      if (error.code !== 'MODULE_NOT_FOUND' || context.parentURL !== miyoURL
          || !/^miyojs-filter-[a-z0-9_.-]+$/i.test(specifier)) throw error;
      const filename = fs.realpathSync(requireFromGhost.resolve(specifier));
      if (!filename.startsWith(ghostModules + path.sep)
          || !/\.(?:js|cjs|mjs|coffee)$/i.test(filename)) throw error;
      return nextResolve(filename, context);
    }
  },
});
const Miyo = require(miyoEntry);
const Shiolink = require('./packages/node_modules/miyojs/node_modules/shiolinkjs');
const tokens = selection.tokens();
const entry = tokens.findIndex(item => /miyo-shiolink\.js$/i.test(item.replace(/\\/g, '/')));
const directory = selection.localPath(process.argv[2] || (entry >= 0 ? tokens[entry + 1] : '.') || '.', true);
const engine = new Miyo(Miyo.DictionaryLoader.load_recursive(directory));
const link = new Shiolink(engine);
const lines = readline.createInterface({ input: process.stdin, crlfDelay: Infinity });
let queue = Promise.resolve();
lines.on('line', line => {
  queue = queue.then(async () => {
    if (Buffer.byteLength(line, 'utf8') > 1048576) throw new Error('SHIOLINK line exceeded limit');
    const response = await link.add_line(line);
    if (response != null) process.stdout.write(response);
  }).catch(error => { console.error(error); process.exit(1); });
});
lines.on('close', () => { queue.then(() => engine.unload()).catch(error => { console.error(error); process.exit(1); }); });
