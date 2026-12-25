import { useEffect, useRef } from 'react'

/**
 * Keeps the `[data-current='true']` row of a scrollable list in view as `position` changes.
 *
 * Scrolls the list itself rather than calling `scrollIntoView`, which would also move the page.
 */
export function useFollowCurrent<T extends HTMLElement>(position: unknown, content?: unknown) {
	const listRef = useRef<T>(null)

	useEffect(() => {
		const list = listRef.current
		const row = list?.querySelector<HTMLElement>("[data-current='true']")
		if (!list || !row) return
		const listBox = list.getBoundingClientRect()
		const rowBox = row.getBoundingClientRect()
		if (rowBox.top < listBox.top) list.scrollTop -= listBox.top - rowBox.top
		else if (rowBox.bottom > listBox.bottom) list.scrollTop += rowBox.bottom - listBox.bottom
	}, [position, content])

	return listRef
}
