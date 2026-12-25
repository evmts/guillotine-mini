'use client'

import { useEffect, useState, type ReactNode } from 'react'
import { useFollowCurrent } from './useFollowCurrent'

/**
 * A scroll container that keyboard users can reach.
 *
 * It only becomes a focusable, named region while its content actually overflows, so it adds no
 * empty tab stops at widths where everything fits. Pass `follow` to keep the row marked
 * `data-current='true'` in view as that value changes.
 */
export function ScrollRegion({
	label,
	className,
	as: Tag = 'div',
	follow,
	children,
}: {
	label: string
	className: string
	as?: 'div' | 'pre'
	follow?: unknown
	children: ReactNode
}) {
	const ref = useFollowCurrent<HTMLDivElement & HTMLPreElement>(follow)
	const [overflows, setOverflows] = useState(false)

	useEffect(() => {
		const el = ref.current
		if (!el) return
		const measure = () =>
			setOverflows(el.scrollWidth > el.clientWidth + 1 || el.scrollHeight > el.clientHeight + 1)
		const observer = new ResizeObserver(measure)
		const observeContent = () => {
			observer.disconnect()
			observer.observe(el)
			for (const child of el.children) observer.observe(child)
			measure()
		}
		observeContent()
		const mutations = new MutationObserver(observeContent)
		mutations.observe(el, { childList: true, characterData: true, subtree: true })
		return () => {
			mutations.disconnect()
			observer.disconnect()
		}
	}, [ref, Tag])

	return (
		<Tag
			ref={ref}
			className={`gm-scroll ${className}`}
			{...(overflows ? { tabIndex: 0, role: 'region', 'aria-label': label } : {})}
		>
			{children}
		</Tag>
	)
}
