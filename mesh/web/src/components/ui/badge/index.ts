import { cva, type VariantProps } from 'class-variance-authority'

export { default as Badge } from './Badge.vue'

export const badgeVariants = cva(
  'inline-flex items-center gap-1 rounded-md border px-2 py-0.5 text-xs font-medium transition-colors',
  {
    variants: {
      variant: {
        default: 'border-transparent bg-primary/15 text-primary',
        secondary: 'border-border bg-secondary text-secondary-foreground',
        destructive: 'border-rose-500/30 bg-rose-500/12 text-rose-500 dark:text-rose-400',
        outline: 'border-border text-foreground',
        success:
          'border-emerald-500/30 bg-emerald-500/12 text-emerald-600 dark:text-emerald-400',
        warning:
          'border-amber-500/30 bg-amber-500/12 text-amber-600 dark:text-amber-400',
        info: 'border-sky-500/30 bg-sky-500/12 text-sky-600 dark:text-sky-400',
      },
    },
    defaultVariants: {
      variant: 'default',
    },
  },
)

export type BadgeVariants = VariantProps<typeof badgeVariants>
