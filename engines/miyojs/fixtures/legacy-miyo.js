'use strict';

// Model the original synchronous call_entry contract for the selection test.
module.exports = BundledMiyo => class extends BundledMiyo {
  request(request) {
    if (request.headers.get('ID') === 'version') {
      return String(this.make_value('1.0.5 author fixture', request));
    }
    return super.request(request);
  }

  call_entry(entry, request, id, stash) {
    if (id !== 'OnOurinLegacyJoin') return super.call_entry(entry, request, id, stash);
    const parts = entry?.argument?.join;
    if (parts) return parts.map(part => this.call_entry(part, request, id, stash)).join('');
    return entry?.argument?.text ?? entry;
  }
};
