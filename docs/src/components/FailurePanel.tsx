import type { FailureExplanation } from './explainFailure'

interface Props {
	explanation: FailureExplanation
	onJump: (step: number) => void
	current: number | null
}

function evidenceValue(label: string, value: string) {
	// Keep the full address available without splitting it across several lines.
	if (label.startsWith('CALL (depth ') && /^0x[0-9a-f]{40}$/.test(value)) {
		return <b title={value} aria-label={value}>{value.slice(0, 6)}…{value.slice(-4)}</b>
	}
	return <b>{value}</b>
}

export function FailurePanel({ explanation, onJump, current }: Props) {
	const { summary, evidence, branchStep, failureStep, confidence } = explanation
	const points = [...evidence]
	if (branchStep !== null && !points.some(point => point.step === branchStep)) {
		points.push({ step: branchStep, label: 'Branch', value: 'JUMPI' })
	}
	if (failureStep !== null && !points.some(point => point.step === failureStep)) {
		points.push({ step: failureStep, label: 'Failure', value: confidence === 'observed' ? 'REVERT' : 'Inspect halt' })
	}
	return (
		<section className="wp-failure" aria-label="Failure analysis">
			<strong>{confidence === 'observed' ? 'Why the last run stopped' : 'What the trace shows for the last run'}</strong>
			<p role="status">{summary}</p>
			{points.length > 0 && (
				<div role="group" aria-label="Jump to trace evidence">
					<p className="wp-hint">Select a step to inspect the stack before that instruction.</p>
					<div className="wp-evidence">
						{points.map(({ step, label, value }) => (
							<button
								key={step + ':' + label}
								type="button"
								aria-pressed={current === step}
								onClick={() => onJump(step)}
							>
								<span>Step {step + 1} · {label === 'RETURNDATACOPY' ? 'Copy error data' : label}</span>
								{evidenceValue(label, value)}
							</button>
						))}
					</div>
				</div>
			)}
		</section>
	)
}
