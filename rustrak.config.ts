import { defineConfig } from '@rustrak/plugin';

export default defineConfig({
  name: 'Game Growth',
  rustrak: '>=0.39.1',
  icon: 'performance',
  storageMb: 512,
  permissions: {
    analytics: { scope: 'project', actions: ['read'] },
    controls: { scope: 'project', actions: ['update'] },
    finance: { scope: 'project', actions: ['create'] },
  },
});
