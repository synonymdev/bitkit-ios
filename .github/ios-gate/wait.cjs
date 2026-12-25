module.exports = async (github, context, name) => {
  for (;;) {
    const { data: { jobs } } = await github.rest.actions.listJobsForWorkflowRun({
      ...context.repo, run_id: context.runId
    })
    const job = jobs.find(j => j.name === name)
    if (job?.status === 'completed') {
      if (job.conclusion !== 'success') throw new Error(`${name}: ${job.conclusion}`)
      return
    }
    await new Promise(resolve => setTimeout(resolve, 15000))
  }
}
