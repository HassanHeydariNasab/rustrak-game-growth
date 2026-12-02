import { defineConfig } from '@rustrak/plugin';

export default defineConfig({
  name: 'Game Growth',
  rustrak: '>=0.37.0, <0.38.0',
  icon: 'performance',
  storageMb: 512,
  permissions: {
    analytics: { scope: 'project', actions: ['read'] },
    controls: { scope: 'project', actions: ['update'] },
    finance: { scope: 'project', actions: ['create'] },
  },
});
