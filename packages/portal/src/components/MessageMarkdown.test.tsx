import { renderToStaticMarkup } from 'react-dom/server'
import { describe, expect, it } from 'vitest'
import MessageMarkdown from './MessageMarkdown'

const html = (content: string) => renderToStaticMarkup(<MessageMarkdown content={content} />)

describe('MessageMarkdown', () => {
  it('renders the Markdown agents reply with', () => {
    const out = html('### GitHub\n\n- **Description:** Setup\n\n| A | B |\n|---|---|\n| `x` | y |')
    expect(out).toContain('<h3>GitHub</h3>')
    expect(out).toContain('<strong>Description:</strong>')
    expect(out).toContain('<table')
    expect(out).toContain('<code>x</code>')
  })

  it('opens web links in a new tab and drops links with unsafe or unknown schemes', () => {
    expect(html('[repo](https://github.com/x/y)')).toContain('<a href="https://github.com/x/y" target="_blank" rel="noopener noreferrer">repo</a>')
    const sandbox = html('[Download](sandbox:/mnt/data/test.png)')
    expect(sandbox).toContain('<span>Download</span>')
    expect(sandbox).not.toContain('href')
    expect(html('[x](javascript:alert(1))')).not.toContain('javascript:')
  })

  it('does not render raw HTML', () => {
    const out = html('<img src=x onerror=alert(1)>')
    expect(out).not.toContain('<img')
  })
})
