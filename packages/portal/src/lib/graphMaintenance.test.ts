import { describe, it, expect } from 'vitest'
import { maintenanceOutcome } from '@/components/GraphMaintenance'
describe('maintenanceOutcome', () => {
  it('words recorded outcomes', () => {
    expect(maintenanceOutcome(null)).toBe('Has not run yet')
    expect(maintenanceOutcome('planned:1')).toBe('Queued planning for 1 path')
    expect(maintenanceOutcome('expired:3')).toBe('Expired 3 stale assignments')
    expect(maintenanceOutcome('skipped_busy')).toMatch(/Skipped/)
  })
})
