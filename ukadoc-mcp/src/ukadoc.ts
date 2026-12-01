const UKADOC_BASE_URL = 'https://ukatech.shillest.net/ukadoc-spec';

export interface SearchResult {
  url: string;
  title: string;
  snippet: string;
}

export interface Category {
  name: string;
  path: string;
  description: string;
}

const CATEGORIES: Category[] = [
  {
    name: 'Sakura Script',
    path: '/list_sakura_script.html',
    description: 'Sakura Script function reference',
  },
  {
    name: 'Property System',
    path: '/list_propertysystem.html',
    description: 'Property system documentation',
  },
  {
    name: 'SHIORI 3.0 Specification',
    path: '/spec_shiori3.html',
    description: 'SHIORI 3.0M specification',
  },
  {
    name: 'SSTP Protocol',
    path: '/spec_sstp.html',
    description: 'SSTP 1.xM protocol specification',
  },
  {
    name: 'Plugin 2.0 Specification',
    path: '/spec_plugin.html',
    description: 'Plugin 2.0M specification',
  },
  {
    name: 'Ghost Development Guide',
    path: '/manual_ghost.html',
    description: 'Ghost creation guide',
  },
];

export async function searchUkadoc(query: string): Promise<SearchResult[]> {
  const needle = query.trim().toLowerCase();
  if (!needle) return [];
  const pages = await Promise.all(CATEGORIES.map(category => fetchPage(category.path)));
  const results: SearchResult[] = [];

  for (const [index, category] of CATEGORIES.entries()) {
    const lines = pages[index]
      .replace(/<(script|style)\b[^>]*>[\s\S]*?<\/\1>/gi, '')
      .replace(/<\/(?:dt|dd|li|p|h[1-6]|code)>/gi, '\n')
      .split('\n');

    for (const line of lines) {
      const text = line.replace(/<[^>]*>/g, '').trim();
      const match = text.toLowerCase().indexOf(needle);
      if (match < 0) continue;
      const start = Math.max(0, match - 60);
      results.push({
        url: UKADOC_BASE_URL + category.path,
        title: category.name,
        snippet: text.slice(start, start + 200),
      });
      if (results.length === 20) return results;
    }
  }

  return results;
}

export async function getUkadocPage(path: string): Promise<string> {
  return fetchPage(path);
}

export async function listCategories(): Promise<Category[]> {
  return CATEGORIES;
}

async function fetchPage(path: string): Promise<string> {
  const legacyPage = path.match(/^\/manual\/([a-z0-9_]+\.html)$/i)?.[1];
  if (legacyPage) path = legacyPage === 'ghost_create.html' ? '/manual_ghost.html' : '/' + legacyPage;
  if (!/^\/[a-z0-9_./-]+$/i.test(path) || path.split('/').includes('..')) {
    throw new Error('Provide a relative UKADOC path.');
  }
  const url = `${UKADOC_BASE_URL}${path}`;
  try {
    const response = await fetch(url, { signal: AbortSignal.timeout(8000) });
    if (!response.ok) {
      throw new Error(`HTTP ${response.status}: ${response.statusText}`);
    }
    return await response.text();
  } catch (error) {
    throw new Error(`Failed to fetch ${url}: ${error instanceof Error ? error.message : 'Unknown error'}`);
  }
}
