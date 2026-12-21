import { createRequire } from 'node:module';
import { fileURLToPath } from 'node:url';
import { build } from 'vite';

const require = createRequire(import.meta.url);
const location = path => fileURLToPath(new URL(path, import.meta.url));
const shared = new Map([
  ['react', 'React'],
  ['react-dom', 'ReactDOM'],
  ['react/jsx-runtime', 'jsxRuntime'],
  ['@rustrak/ui', 'designSystem'],
]);

await build({
  configFile: false,
  logLevel: 'warn',
  define: { 'process.env.NODE_ENV': JSON.stringify('production') },
  plugins: [{
    name: 'rustrak-shared-react',
    enforce: 'pre',
    resolveId(id) {
      if (shared.has(id)) return '\0rustrak:' + id;
    },
    load(id) {
      if (!id.startsWith('\0rustrak:')) return;
      const name = id.slice('\0rustrak:'.length);
      const keys = Object.keys(require(name)).filter(key => key !== 'default' && /^[\w$]+$/.test(key));
      return [
        'const module = globalThis.__rustrak.' + shared.get(name) + ';',
        'const shared = module.default ?? module;',
        'export default shared;',
        ...keys.map(key => 'export const ' + key + ' = module.' + key + ' ?? shared.' + key + ';'),
      ].join('\n');
    },
  }],
  build: {
    outDir: location('../src/public'),
    emptyOutDir: false,
    lib: {
      entry: location('../src/ui/routes/project/sql-renderers.ts'),
      name: '__gameGrowthSqlRenderers',
      formats: ['iife'],
      fileName: () => 'sql-renderers.js',
    },
  },
});
