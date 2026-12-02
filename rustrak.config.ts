import { defineConfig } from '@rustrak/plugin';

export default defineConfig({
  name: 'Game Growth',
  rustrak: '>=0.36.1, <0.37.0',
  icon: 'performance',
  storageMb: 512,
  settings: {
    onboardingMode: { type: 'select', scope: 'project', options: ['tutorial', 'first-match'], default: 'tutorial' },
  },
  permissions: {
    analytics: { scope: 'project', actions: ['read'] },
    controls: { scope: 'project', actions: ['update'] },
    finance: { scope: 'project', actions: ['create'] },
  },
});
