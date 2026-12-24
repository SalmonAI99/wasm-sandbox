// Set the palette before loading styles to avoid a bright first frame.
try {
  document.documentElement.dataset.theme=localStorage.getItem('moon-theme') || 'system'
} catch {}
