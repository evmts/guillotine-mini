import type { FailureExplanation } from './explainFailure'

interface Props {
	explanation: FailureExplanation
	onJump: (step: number) => void
	current: number | null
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
				<div className="wp-evidence" role="group" aria-label="Jump to trace evidence">
					{points.map(({ step, label, value }) => (
						<button
							key={step + ':' + label}
							type="button"
							aria-pressed={current === step}
							onClick={() => onJump(step)}
						>
							<span>Step {step + 1} · {label}</span>
							<b>{value}</b>
						</button>
					))}
				</div>
			)}
		</section>
	)
}
