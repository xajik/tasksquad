import ReactMarkdown, { type Components } from 'react-markdown'
import remarkGfm from 'remark-gfm'

// Agent replies are Markdown, as the Mac and iOS apps already show them. Raw HTML is dropped
// (react-markdown ignores it), and links with a scheme it doesn't allow, such as the
// `sandbox:` paths Codex writes, lose their href and show as plain text.
const COMPONENTS: Components = {
  a({ node: _node, href, children }) {
    if (!href) return <span>{children}</span>
    const external = /^https?:/i.test(href)
    return <a href={href} {...(external ? { target: '_blank', rel: 'noopener noreferrer' } : {})}>{children}</a>
  },
  table({ node: _node, children }) {
    return <div className="my-2 max-w-full overflow-x-auto rounded-md border [contain:inline-size]">
      <table className="w-full text-left text-xs">{children}</table>
    </div>
  },
  th({ node: _node, children }) {
    return <th scope="col" className="bg-muted px-2.5 py-1.5 font-semibold">{children}</th>
  },
  td({ node: _node, children }) {
    return <td className="border-t px-2.5 py-1.5 align-top">{children}</td>
  },
}

export default function MessageMarkdown({ content }: { content: string }) {
  return (
    <div className="prose max-w-none text-sm leading-relaxed break-words dark:prose-invert">
      <ReactMarkdown remarkPlugins={[remarkGfm]} components={COMPONENTS}>{content}</ReactMarkdown>
    </div>
  )
}
