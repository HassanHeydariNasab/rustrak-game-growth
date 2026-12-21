const platforms = {
  android: 'Android',
  web: 'Web',
  editor: 'Editor',
  ios: 'iOS',
  windows: 'Windows',
  macos: 'macOS',
  linux: 'Linux',
  bsd: 'BSD',
  visionos: 'visionOS',
};

export function PlatformOptions() {
  return <>{Object.entries(platforms).map(([value, label]) => <option key={value} value={value}>{label}</option>)}</>;
}

export function platformLabel(value: string) {
  return platforms[value as keyof typeof platforms] ?? value;
}
