if (!process.execArgv.includes('--no-addons')) {
  throw new Error('Native addons enabled');
}

exports.local_probe = { type: 'data-value', filter: () => 'ghost-local filter' };
