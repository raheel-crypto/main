/**
 * Runs an OrderFormScheduledWork action on a schedule ('hourly' or 'digest'). The
 * worker is looked up by name, so it and the classes it uses stay deployable
 * while this is scheduled.
 *
 * Schedule, check or stop: scripts/apex/scheduleOrderFormJobs.apex.
 */
public with sharing class OrderFormJobsScheduler implements Schedulable {

    private final String action;

    public OrderFormJobsScheduler(String action) {
        this.action = action;
    }

    public void execute(SchedulableContext sc) {
        Type worker = Type.forName('OrderFormScheduledWork');
        if (worker == null) return;
        Object message = ((Callable) worker.newInstance()).call(action, new Map<String, Object>());
        System.debug(LoggingLevel.INFO, 'Order form jobs (' + action + '): ' + message);
    }
}
