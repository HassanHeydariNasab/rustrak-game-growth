import { defineConfig } from '@rustrak/plugin';

export default defineConfig({
  name: 'Game Growth',
  rustrak: '>=0.40.2',
  icon: 'performance',
  network: { allowedHosts: [{ setting: 'backendHost' }] },
  settings: {
    backendHost: { type: 'text', default: 'game-growth' },
    backendPort: { type: 'number', default: 8081, integer: true, min: 1, max: 65535 },
    eventTransformationSql: { type: 'text', scope: 'project', default: '' },
    backendToken: { type: 'secret', required: true },
  },
  permissions: {
    analytics: { scope: 'project', actions: ['read'] },
    controls: { scope: 'project', actions: ['update'] },
    finance: { scope: 'project', actions: ['create'] },
  },
});
